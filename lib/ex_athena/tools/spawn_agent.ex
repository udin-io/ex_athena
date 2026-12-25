defmodule ExAthena.Tools.SpawnAgent do
  @moduledoc """
  Synchronously run a sub-agent-loop with its own prompt, tools, and budget.

  Useful for delegating a bounded task (exploring a codebase, summarising a
  file) to a fresh conversation with its own message history — so the parent
  loop doesn't pay the token cost of the sub-task's intermediate steps.

  Three rails bound the worker tree: `max_agent_depth` (how deep delegation
  may nest), `max_agents_per_run` (how many workers a whole run may spawn —
  see `ExAthena.Agents.Quota`) and the write rail (a brief that orders a file
  handed to a worker with no tool that can write one — see
  `ExAthena.Agents.WriteBrief`). All three refuse with an error the model
  reads, in `execute/2` and before any worker slot is claimed.

  Arguments:

    * `prompt` (required) — the sub-agent's opening message.
    * `agent` (optional) — name of an `ExAthena.Agents` definition (e.g.
      `"explore"`). The definition's `model`, `provider`, `tools`,
      `permissions`, `mode`, `isolation`, and system-prompt body apply
      automatically; explicit args still override.
    * `tools` (optional) — list of tool names to expose to the sub-agent; defaults
      to whatever the parent had (minus PlanMode + SpawnAgent to avoid loops).
    * `max_iterations` (optional, default 50, floored UP to 50, capped at
      `agents.max_requested_iterations`, default 200) — worker loop budget.
    * `system_prompt` (optional) — system prompt override for the sub-agent.

  Workers run in the parent's working directory — there is no model-facing
  cwd arg (models passed junk paths and workers explored the wrong project).
  Hosts may override via `ctx.assigns[:spawn_agent_opts][:cwd]`. An
  orchestrator that made a git worktree names it once with
  `ExAthena.Tools.SetWorkingFolder`, which accepts only a worktree of the
  parent's repo inside the confinement roots (`ExAthena.Agents.RunFolder`);
  every worker after that starts there.

  Inherits the parent's provider / model / permissions unless overridden in
  `ctx.assigns[:spawn_agent_opts]`.

  ## Guardrail inheritance

  A child is never MORE privileged than its parent: the parent's
  confinement roots, `disallowed_tools` / `allowed_tools`, `can_use_tool`
  approval callback, phase, and deny-capable `PreToolUse` hooks are clamped
  onto every spawn. Agent definitions and model args may narrow these
  further but can never widen them — see `inherit_guardrails/2` for the
  exact combination rules and `docs/13-agents-and-subagents.md` for the
  policy.

  ## Worktree isolation

  When the chosen agent definition declares `isolation: :worktree` and the
  parent's cwd is a clean git repo with `git` on PATH, the subagent runs
  in a freshly-created worktree under `~/.cache/ex_athena/worktrees/<sess>/<name>-<n>`.
  If safety checks fail, the subagent transparently falls back to
  `:in_process` — no error.
  """

  alias ExAthena.Agents

  alias ExAthena.Agents.{
    Deadline,
    Journal,
    Quota,
    RunFolder,
    Sidechain,
    Summariser,
    Transcript,
    WriteBrief,
    Worktree
  }

  alias ExAthena.Config
  alias ExAthena.Loop.Terminations
  alias ExAthena.Orchestrator.AgentInfo
  alias ExAthena.Tuning

  @behaviour ExAthena.Tool

  # One tool call ≈ one iteration on local models. 25 turns (user-tuned):
  # with tool-output caps + the Completed/Remaining failure handoff, a
  # worker that runs out hands its progress to a narrower retry instead of
  # burning an hour spinning. Smaller explicit args are floored UP.
  @default_max_iterations 50

  # Most turns a model may request for a worker (0 = no ceiling).
  @default_max_requested_iterations 200

  # Report cap. Was 8_000 chars (~2k tokens), which clipped 15% of live
  # reports — against an orchestrator whose context peaks around 32k in a
  # 128k+ window, so the budget this protects was never scarce. 24_000 covers
  # every report observed except two outliers, at ~6k tokens on the
  # orchestrator's largest turn.
  @default_result_chars 64_000

  # How much of a lost worker's failure reason reaches the parent. Enough to
  # name the exception and its message; short of the stacktrace behind it.
  @failure_reason_chars 400

  @impl true
  def name, do: "spawn_agent"

  # Workers run SERIALLY within a turn: the concurrent path would subject a
  # spawn to the per-tool timeout (tool_timeout_ms, default 60s) and kill
  # legitimate multi-minute workers mid-task (observed live as a run crash).
  # SpawnAgent manages its own generous timeout via Task.yield, and on
  # single-slot local providers concurrent workers would serialize at the
  # GPU gate anyway. Revisit per-tool timeouts if multi-slot fan-out lands.
  @impl true
  def parallel_safe?, do: false

  @impl true
  def description,
    do:
      "Run a synchronous sub-agent with its own fresh conversation to accomplish a focused sub-task. Returns the sub-agent's final text."

  @impl true
  def schema do
    %{
      type: "object",
      properties: %{
        prompt: %{type: "string"},
        agent: %{
          type: "string",
          description: "Name of an agent definition (e.g. \"explore\", \"plan\"). Optional."
        },
        tools: %{type: "array", items: %{type: "string"}},
        max_iterations: %{type: "integer"},
        system_prompt: %{type: "string"},
        todo: %{
          type: "string",
          description:
            "Exact content of the todo item this sub-agent works on. When the sub-agent succeeds, that todo is marked completed automatically."
        },
        objective: %{
          type: "string",
          description: "What the worker must accomplish."
        },
        expected_output: %{
          type: "string",
          description: "Exactly what the worker should return."
        },
        tool_guidance: %{
          type: "string",
          description: "Which tools/sources to use."
        },
        boundaries: %{
          type: "string",
          description: "What is out of scope / must not be touched."
        },
        max_result_chars: %{
          type: "integer",
          description: "Truncate the sub-agent's returned summary to this many characters."
        }
      },
      required: ["prompt"]
    }
  end

  # Task brief for strict spawns (every top-level chat). NOTHING is rejected —
  # live testing showed every rejection class just burns turns (small models
  # repeat the identical invalid call verbatim instead of repairing). Every
  # missing field gets a runtime default; the brief is enrichment when the
  # model provides it, never a wall.
  @brief_defaults %{
    "expected_output" =>
      "a self-contained summary (max 300 words) of findings, decisions, and files changed",
    "tool_guidance" => "Use any available tools as needed.",
    "boundaries" => "Do only this step; do not start or modify anything outside its scope."
  }
  @brief_fields ~w(objective expected_output tool_guidance boundaries)

  # Max agent nesting depth (0 = main/orchestrator, 1 = its workers, 2 = a
  # worker's own helpers). One level of delegation below a worker is enough to
  # split a task up; below that the orchestrator is reading a summary of a
  # summary of a summary, and a depth-5 tree was observed reaching 33 nodes.
  # See the depth rail in execute/2.
  @default_max_agent_depth 2

  # What says where a model call goes.
  @provider_keys [:provider, :model, :base_url, :api_key]

  # Working time a worker gets when nothing narrower applies. See
  # `configured_timeout/1` and `ExAthena.Agents.Deadline`.
  @default_timeout_ms 1_800_000

  # No total-token ceiling for a worker unless the host sets one. The running
  # total says nothing about whether the next call fits the model, and it
  # stopped workers that could go on (issue 310). The turn limit and the
  # clock bound a runaway. 0 = off.
  @default_worker_input_tokens 0

  # Conclusions carried in a handoff digest. Tune via
  # config :ex_athena, :agents, digest_findings:.
  @default_digest_findings 3

  # Write rail on/off. 1 = on, 0 = off (the settings modal's convention for a
  # boolean). Tune via config :ex_athena, :agents, write_brief_rail:.
  @default_write_brief_rail 1

  # How often `await_worker/3` re-reads the worker's accrued queue credit
  # while blocked on it. Only bounds how late a deadline extension is noticed.
  @poll_ms 1_000

  # Which terminations hand the parent the worker's OWN report rather than a
  # digest rebuilt here. Derived, not written out, so a new success subtype
  # cannot be added to `Terminations` and silently miss this branch.
  @success_terminations Enum.filter(Terminations.all(), &Terminations.success?/1)

  # Where the worker's instruction comes from, in order of preference.
  #
  # The orchestration protocol asks the model for a four-field brief
  # (objective / expected_output / tool_guidance / boundaries) plus `todo:`
  # and never mentions `prompt` — only the JSON schema does. Models therefore
  # produce complete, well-formed briefs with no `prompt` key, which used to
  # hard-fail as `:missing_prompt`. That was the single wall in a module whose
  # stated design is "every missing field gets a runtime default, never a
  # wall" (see @brief_defaults), and a rejection just makes small models
  # repeat the identical call. `objective` carries the same instruction;
  # `todo` is the next best source.
  @prompt_sources ~w(prompt objective todo)

  @impl true
  def execute(args, ctx) when is_map(args) do
    assigns = ctx.assigns || %{}
    todo = Map.get(args, "todo")
    prompt = resolve_prompt(args)
    args = if is_binary(prompt), do: Map.put(args, "prompt", prompt), else: args

    cond do
      is_nil(prompt) ->
        {:error, :missing_prompt}

      Map.get(assigns, :agent_depth, 0) >= max_agent_depth(assigns) ->
        # Nesting-depth rail: agents may delegate sub-agents up to a
        # configurable max depth (config :ex_athena, max_agent_depth, default
        # #{@default_max_agent_depth}; per-run via assigns[:max_agent_depth]).
        # A hard ceiling is kept on purpose — on a single GPU slot an unbounded
        # worker tree serializes through one queue and a degenerate model could
        # spawn forever.
        {:error,
         "maximum nesting depth (#{max_agent_depth(assigns)}) reached: " <>
           "finish this step yourself and report back"}

      is_binary(todo) and MapSet.member?(Map.get(assigns, :completed_todos, MapSet.new()), todo) ->
        # Don't-repeat-steps rail: a completed todo must never re-run a
        # 30-min worker. Short-circuit instantly.
        {:error,
         "Step #{inspect(todo)} is already complete — do not re-run it. " <>
           "Build on the recorded findings and move to the next pending todo."}

      true ->
        # The agent definition is resolved HERE, not at its old site inside
        # `do_execute/6`, so the write rail below can read the worker's
        # effective toolset before `Quota.claim/1` spends one of the run's 24
        # slots — the quota has no release, so a refusal placed after it would
        # burn a slot per repeat of the same brief. `resolve_agent/2` has no
        # side effects; it may read the three agent directories when
        # `assigns[:agents]` is unset, which is why the result is threaded
        # down rather than resolved twice.
        resolved = resolve_agent(args, ctx)

        case write_brief_refusal(args, resolved, assigns) do
          nil -> do_execute(fill_brief_defaults(args, ctx), prompt, ctx, resolved)
          message -> {:error, message}
        end
    end
  end

  def execute(_, _), do: {:error, :missing_prompt}

  # The worker's task returns `{:ok, {:ok, result}}` once it finished.
  defp save_helper_chat(ctx, sub_id, prompt, {:ok, {:ok, result}}),
    do: save_helper_chat(ctx, sub_id, prompt, {:ok, result})

  defp save_helper_chat(
         %{session_id: parent} = ctx,
         sub_id,
         prompt,
         {:ok, %{messages: [_ | _] = messages}}
       ) do
    # Only under a chat that exists: a run with no saved chat keeps its
    # helpers' transcripts out of the user's chat folder.
    if ExAthena.Chats.valid_id?(sub_id) and match?({:ok, _}, ExAthena.Chats.version(parent)) do
      title =
        prompt
        |> to_string()
        |> String.split("\n", trim: true)
        |> List.first("")
        |> String.slice(0, 60)

      with {:ok, _} <-
             ExAthena.Chats.create(%{
               id: sub_id,
               cwd: ctx.cwd,
               title: title,
               parent: %{chat: parent, step: ctx.tool_call_id}
             }) do
        ExAthena.Chats.sync(sub_id, messages)
      end
    end
  rescue
    _ -> :ok
  end

  defp save_helper_chat(_ctx, _sub_id, _prompt, _result), do: :ok

  defp resolve_prompt(args) do
    Enum.find_value(@prompt_sources, fn key ->
      case Map.get(args, key) do
        value when is_binary(value) -> if blank?(value), do: nil, else: value
        _ -> nil
      end
    end)
  end

  # Write rail: a worker with no file-writing tool cannot deliver a brief that
  # orders a file, and the pair is expensive to discover at runtime — live, a
  # read-only `explore` spent 24.6 minutes and 540K input tokens on a report
  # nobody could save (issue 217). Refuse here, before the claim, with an
  # error naming the agent's real tools and the write-capable alternative.
  #
  # The detector is deliberately conservative; see `ExAthena.Agents.WriteBrief`
  # for what it will and will not match. It is also the one rail here that
  # reads English rather than a number, so it can be wrong in a way a depth
  # or a deadline cannot — `config :ex_athena, :agents, write_brief_rail: 0`
  # stands it down without waiting for a release.
  defp write_brief_refusal(args, {agent_def, _base_opts}, assigns) do
    if Tuning.get(:agents, :write_brief_rail, @default_write_brief_rail) == 0 do
      nil
    else
      WriteBrief.refusal(
        WriteBrief.brief(args),
        effective_tools(args, agent_def, assigns),
        agent_def && agent_def.name
      )
    end
  end

  # The toolset the worker will actually run with. Shared with `do_execute/6`
  # so the rail can never judge a different toolset from the one granted.
  defp effective_tools(args, agent_def, assigns) do
    child_depth = Map.get(assigns, :agent_depth, 0) + 1

    resolve_tools(
      Map.get(args, "tools"),
      agent_def && agent_def.tools,
      child_depth < max_agent_depth(assigns)
    )
  end

  defp do_execute(args, prompt, ctx, resolved) do
    assigns = ctx.assigns || %{}
    now = System.monotonic_time(:millisecond)

    # Both rails refuse the way the depth rail does — an error the model reads,
    # naming what to do instead. A refused spawn is not a failed run: the
    # orchestrator still holds every result it has already collected.
    case Deadline.for_child(assigns, configured_timeout(assigns), now) do
      :exhausted ->
        {:error,
         "not started: the run's deadline is exhausted. " <>
           "Stop delegating and finish with what you already have."}

      {:ok, deadline} ->
        claim_and_spawn(args, prompt, ctx, assigns, deadline, now, resolved)
    end
  end

  defp claim_and_spawn(args, prompt, ctx, assigns, deadline, now, resolved) do
    case Quota.claim(assigns) do
      :exhausted ->
        quota_refusal(assigns)

      {:ok, spawned} ->
        {result, sub_id} = do_execute(args, prompt, ctx, deadline, deadline - now, resolved)
        annotate_allowance(result, allowance_line(assigns, spawned, sub_id))
    end
  end

  # The allowance running out is a fact about the run, not a mistake by the
  # model that asked for a worker, so the first refusal is `:uncounted` — a
  # counted one killed session 5906635b743d's shape of orchestrator, whose
  # only turn-based guard is the mistake counter. Asking AGAIN after being
  # told no is a mistake, and that is what still bounds a model which keeps
  # calling: `Quota.record_refusal/1` counts them.
  defp quota_refusal(assigns) do
    text =
      "not started: this run has already spawned its full allowance of " <>
        "#{Quota.limit(assigns)} workers (#{allowance_text(Quota.limit(assigns), Quota.limit(assigns))}). " <>
        "Do the remaining work yourself, or finish with what you already have."

    case Quota.record_refusal(assigns) do
      :first -> {:error, :uncounted, text}
      :repeat -> {:error, text}
    end
  end

  # Every spawn result carries the count AND the worker's id — the two things
  # nothing else tells the caller. Session 227f7f480afa learned its allowance
  # was gone only when a spawn was refused, having spent its last two slots on
  # 30-minute retries of one bug. Session 272a4251558c had the count but not
  # the id: "worker 1 of 24" was the only worker-ish number anywhere in its
  # context, so it guessed `subagent_id: "1"`, then `"worker_1"`, and burned
  # two mistakes before re-delegating work it already had. One line, not two —
  # the id rides on the allowance line that already exists (#228) rather than
  # adding a second `[runtime]` line to every result — and it is present even
  # when the run is unbounded, because the worker it names is real either way.
  defp allowance_line(assigns, spawned, sub_id) do
    case Quota.remaining(assigns) do
      :unbounded ->
        "[runtime] " <> worker_id_note(sub_id)

      remaining ->
        "[runtime] " <>
          allowance_text(spawned, Quota.limit(assigns), remaining) <>
          " " <> worker_id_note(sub_id)
    end
  end

  defp worker_id_note(sub_id),
    do: "Worker id: #{sub_id} — read its full report or journal with read_worker_report."

  defp allowance_text(spawned, limit, remaining \\ 0)

  defp allowance_text(spawned, limit, 1),
    do: "worker #{spawned} of #{limit} this run; 1 left — this is your LAST worker."

  defp allowance_text(spawned, limit, 0),
    do: "worker #{spawned} of #{limit} this run; none left."

  defp allowance_text(spawned, limit, remaining),
    do: "worker #{spawned} of #{limit} this run; #{remaining} left."

  defp annotate_allowance(result, line) do
    case result do
      {:ok, text, ui} -> {:ok, append_line(text, line), ui}
      {:ok, text} -> {:ok, append_line(text, line)}
      {:error, :uncounted, text} -> {:error, :uncounted, append_line(text, line)}
      {:error, reason} when is_binary(reason) -> {:error, append_line(reason, line)}
      other -> other
    end
  end

  # Its own line, so `ExAthena.Provenance.scan/1` still reads the footer above
  # it and a worker's report is never run together with the runtime's note.
  defp append_line(text, line), do: to_string(text) <> "\n" <> line

  # A `:budget_handback` worker took the success path, which is the point: the
  # parent reads its own account of itself. But success is also what the
  # chat's finish checks, `any_tool_success?` and the Coordinator count,
  # and by that reckoning a worker that ran out of clock now looks like one
  # that finished. So the runtime says it did not, above the report.
  #
  # The RUNTIME writes this, rather than the brief asking the worker to say it.
  # A model's compliance under budget pressure is exactly what is not
  # dependable — it is why the handback stage takes the tools away instead of
  # asking nicely (see `ExAthena.Loop.BudgetPressure`) — so a line that matters
  # to the parent's planning cannot be left to the worker to remember.
  defp prepend_handback_notice(text, %ExAthena.Result{finish_reason: :budget_handback}) do
    "[runtime] This worker stopped on its TIME budget, not because it finished. " <>
      "What follows is its own report, written on a final turn with no tools: what it " <>
      "produced, what it left unverified, and what remains. Treat the remainder as " <>
      "outstanding — re-delegate it as a smaller slice, or finish it without another worker.\n" <>
      to_string(text)
  end

  defp prepend_handback_notice(text, _sub_result), do: text

  # 30 min wall clock — covers the 25-iteration budget on a local model at
  # 30–90s/turn plus single-slot queue waits.
  #
  # Still NOT model-controllable: small models supplied self-sabotaging 30–60s
  # budgets that killed the worker after one turn (same lesson as cwd). The
  # host's `spawn_agent_opts[:timeout_ms]` wins, because a host setting it per
  # run means it; below that it resolves from config, which is what puts it in
  # the settings modal beside `loop.handback_at_percent` — the stage that
  # decides how much of this budget is kept back for the worker's report.
  defp configured_timeout(assigns) do
    case (assigns[:spawn_agent_opts] || [])[:timeout_ms] do
      n when is_integer(n) and n > 0 -> n
      _ -> Tuning.get(:agents, :timeout_ms, @default_timeout_ms)
    end
  end

  defp do_execute(args, prompt, ctx, deadline, timeout, {agent_def, base_opts}) do
    now = System.monotonic_time(:millisecond)
    wait_counter = Deadline.new_counter()

    sub_id = "subagent_" <> (:crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false))

    # The child sits one level below us; it may itself delegate only while it
    # stays under the cap (else its spawn_agent tool would just be a blocked
    # schema burning prompt tokens) — see `effective_tools/3`.
    child_depth = Map.get(ctx.assigns || %{}, :agent_depth, 0) + 1

    sub_opts =
      base_opts
      |> Keyword.put_new(:max_iterations, worker_iterations(Map.get(args, "max_iterations")))
      # Spend rail, off by default. A host that sets a ceiling stops a worker
      # past it with a :capacity termination, so the digest path below hands
      # its findings back like any other unfinished worker. Set it via
      # config :ex_athena, :agents, max_input_tokens: (0 or nil = off).
      |> Keyword.put_new(
        :max_input_tokens,
        Tuning.get(:agents, :max_input_tokens, @default_worker_input_tokens)
      )
      # The worker's per-REQUEST timeout defaults to the spawn timeout —
      # the 60s Request default became receive_timeout and killed workers
      # whose grown prompts made local backends prompt-process >60s before
      # the first streamed byte ("Stream failed: :timeout").
      |> Keyword.put_new(:timeout_ms, timeout)
      |> maybe_put(:system_prompt, Map.get(args, "system_prompt"))
      |> Keyword.put(:tools, effective_tools(args, agent_def, ctx.assigns || %{}))
      |> apply_prompt_suffix(ctx)
      |> attribute_events(sub_id, ctx, args, agent_def, child_depth)
      |> keep_local_calls_local()
      |> put_deadline(deadline, wait_counter, now)
      |> Keyword.put(:parent_session_id, ctx.session_id)
      |> inherit_guardrails(ctx)

    # Worktree isolation lives between resolving the agent and starting the
    # sub-loop so the sub-loop's `:cwd` becomes the worktree path. Falls back
    # to the parent's cwd transparently if any safety check fails.
    {sub_opts, isolation_info} = apply_isolation(agent_def, sub_opts, ctx)

    # After isolation, so the brief names the folder the worker really starts in.
    prompt = compose_worker_prompt(prompt, args, Keyword.fetch!(sub_opts, :cwd))

    # After isolation, so the journal stats the directory the worker really
    # runs in; the FILE stays under our cwd, because a worktree worker's own
    # directory is deleted moments after it finishes. The transcript follows
    # the journal in both respects — same session directory, same parent cwd,
    # same stateless writer — and keeps the prose the journal refuses.
    sub_opts =
      sub_opts
      |> install_journal(ctx, sub_id)
      |> install_transcript(ctx, sub_id)

    parent_hooks = Map.get(ctx.assigns || %{}, :hooks, %{})

    emit_event(ctx, {:subagent_spawn, %{id: sub_id, prompt: prompt}})

    _ =
      ExAthena.Hooks.run_lifecycle(parent_hooks, :SubagentStart, %{
        subagent_id: sub_id,
        prompt: prompt,
        parent_session_id: ctx.session_id,
        agent: agent_def && agent_def.name,
        isolation: isolation_info
      })

    ExAthena.Telemetry.event(
      [:ex_athena, :subagent, :spawn],
      %{},
      %{
        subagent_id: sub_id,
        parent_conversation_id: Map.get(ctx.assigns || %{}, :conversation_id)
      }
    )

    # The worker runs under a Task.Supervisor started HERE, linked to us — not
    # under the global `ExAthena.Tasks`. `async_nolink` still isolates us from
    # the worker's crashes, but the supervisor now shares our fate, so the
    # whole subtree collapses when we die: our death takes the supervisor,
    # which takes the worker, whose death takes the supervisor IT started for
    # its own children, and so on down. Under the global supervisor a killed
    # worker orphaned its descendants — live, 33 of them kept running for 69
    # minutes past the death of the worker that was waiting on them, burning a
    # single-slot GPU on results nobody could receive.
    {:ok, subtree} = Task.Supervisor.start_link([])

    task =
      Task.Supervisor.async_nolink(subtree, fn ->
        ExAthena.Loop.run(prompt, sub_opts)
      end)

    raw_result = await_worker(task, deadline, wait_counter)

    # Reap unconditionally: on timeout this kills the subtree the worker left
    # behind, and on success it retires a supervisor that would otherwise
    # accumulate once per spawn for the rest of our own run.
    stop_subtree(subtree)

    # Persist the sidechain transcript (best-effort; never fails the spawn).
    #
    # Under the PARENT's cwd, never the worker's. A `:worktree`-isolated worker
    # runs in an ephemeral directory that `finalize_isolation/1` deletes eleven
    # lines below (`git worktree remove --force`), so a transcript written to
    # `sub_opts[:cwd]` is written into a grave — and it is exactly the isolated
    # workers whose transcripts are worth reading. The parent's cwd also keeps
    # one run's sidechains in one place, which is what `read_worker_report`
    # resolves against.
    _ =
      Sidechain.write(%{
        cwd: ctx.cwd,
        parent_session_id: ctx.session_id || "unknown",
        subagent_id: sub_id,
        prompt: prompt,
        opts: sub_opts,
        result:
          case raw_result do
            {:ok, r} -> r
            other -> other
          end
      })

    # The helper's transcript as a saved chat of its own, linked to the
    # parent chat and the step that sent it (best-effort, like the sidechain).
    _ = save_helper_chat(ctx, sub_id, prompt, raw_result)

    finalized_isolation = finalize_isolation(isolation_info)

    result =
      case raw_result do
        # The sub-loop ALWAYS returns a Result, including error terminations
        # (error_max_turns, error_no_progress, …). An unfinished worker must
        # surface as a tool ERROR — returning its (usually empty) text as a
        # success left the orchestrator blind to the failure.
        #
        # The list is derived from `Terminations.success?/1` rather than
        # written out, so a new success subtype cannot be added without this
        # branch learning about it — `:budget_handback` (issue 237) is one, and
        # it takes the success path below precisely so the parent reads the
        # worker's own report instead of the digest built here.
        {:ok, {:ok, %ExAthena.Result{finish_reason: finish_reason} = sub_result}}
        when finish_reason not in @success_terminations ->
          _ =
            ExAthena.Hooks.run_lifecycle(parent_hooks, :SubagentStop, %{
              subagent_id: sub_id,
              outcome: :incomplete,
              result: sub_result,
              isolation: finalized_isolation
            })

          # The worker's own account of itself, plus what its tool calls prove.
          # A cut-off worker's conclusions are usually intentions ("one final
          # spot-check, then I'll report"); the footer is the only part of this
          # message that is checkable. Session 5906635b743d re-delegated three
          # workers whose files were already on disk because this branch
          # reported the prose and not the facts.
          digest =
            sub_result
            |> conclusions_digest()
            |> append_provenance(sub_result, worker_cwd(sub_opts, ctx))

          # Surface the failure digest on the agent's Overview entry too.
          case Map.get(ctx.assigns || %{}, :agent_event_sink) do
            sink when is_function(sink, 2) ->
              sink.(
                sub_id,
                {:result_note, "did not finish (#{sub_result.finish_reason}):\n#{digest}"}
              )

            _ ->
              :ok
          end

          unfinished_error(sub_result.finish_reason, digest)

        {:ok, {:ok, %{text: text} = sub_result}} ->
          # A thinking-model worker often ends with a BLANK text channel —
          # its report (and a `finish` deliverable) may be empty while all
          # the findings live in its conclusions ledger (the captured
          # <think> blobs). Fall back text → deliverable → conclusions so
          # the orchestrator never receives an empty summary for real work.
          own_text =
            cond do
              not blank?(text) -> text
              d = deliverable_text(sub_result) -> d
              true -> conclusions_digest(sub_result)
            end

          # The report is BUILT from what the worker said across the whole run,
          # not caught from whatever it said last (issue 251). `own_text` is
          # the fallback, and `fallback_reason` is nil when the summariser
          # produced the report.
          #
          # A `finish` deliverable is the exception, and the only one (issue
          # 263): see `finish_deliverable/1`.
          {text, fallback_reason} =
            case finish_deliverable(sub_result) do
              nil -> summarised_report(own_text, ctx, sub_id, sub_opts)
              deliverable -> {deliverable, nil}
            end

          # Appended AFTER truncation: the report is the worker's account of
          # its work, and a verbose worker must never be able to push the facts
          # about what it actually did out of the orchestrator's view. The
          # fallback notice rides with them for the same reason — it is the
          # line that tells the parent where the rest of the run actually is.
          text =
            text
            |> truncate_result(
              Map.get(args, "max_result_chars") ||
                Tuning.get(:agents, :result_chars, @default_result_chars),
              sub_id
            )
            |> append_provenance(sub_result, worker_cwd(sub_opts, ctx))
            |> prepend_handback_notice(sub_result)
            |> prepend_summariser_notice(fallback_reason, sub_id)

          emit_event(ctx, {:subagent_result, %{id: sub_id, text: text}})

          _ =
            ExAthena.Hooks.run_lifecycle(parent_hooks, :SubagentStop, %{
              subagent_id: sub_id,
              outcome: :ok,
              result: sub_result,
              isolation: finalized_isolation
            })

          ExAthena.Telemetry.event(
            [:ex_athena, :subagent, :stop],
            %{},
            %{subagent_id: sub_id, outcome: :ok}
          )

          ui = subagent_ui(sub_id, sub_result, finalized_isolation)
          {:ok, text, ui}

        {:ok, {:error, reason}} ->
          _ =
            ExAthena.Hooks.run_lifecycle(parent_hooks, :SubagentStop, %{
              subagent_id: sub_id,
              outcome: :error,
              reason: reason,
              isolation: finalized_isolation
            })

          never_started(ctx, sub_id, reason)

        {:exit, reason} ->
          _ =
            ExAthena.Hooks.run_lifecycle(parent_hooks, :SubagentStop, %{
              subagent_id: sub_id,
              outcome: :crash,
              reason: reason,
              isolation: finalized_isolation
            })

          crashed(ctx, sub_id, reason, worker_cwd(sub_opts, ctx))

        nil ->
          _ =
            ExAthena.Hooks.run_lifecycle(parent_hooks, :SubagentStop, %{
              subagent_id: sub_id,
              outcome: :timeout,
              isolation: finalized_isolation
            })

          timed_out(
            ctx,
            sub_id,
            timeout,
            Deadline.waited(%{agent_wait_counters: [wait_counter]}),
            worker_cwd(sub_opts, ctx)
          )
      end

    {result, sub_id}
  end

  # Wait for the worker on its WORKING clock, not the wall clock: time its
  # subtree spends queued for a provider slot is credited back and pushes the
  # deadline out (see `ExAthena.Agents.Deadline`). Polling re-reads the credit
  # as it accrues — the budget can be extended while we are already blocked.
  defp await_worker(task, deadline, counter) do
    case Deadline.remaining(deadline, counter, System.monotonic_time(:millisecond)) do
      left when is_integer(left) and left <= 0 ->
        Task.shutdown(task, :brutal_kill)

      left ->
        wait = if left == :paused, do: @poll_ms, else: min(left, @poll_ms)

        case Task.yield(task, wait) do
          nil -> await_worker(task, deadline, counter)
          result -> result
        end
    end
  end

  # A timed-out worker is brutal-killed, so its `Result` — and with it every
  # finding — dies with the process. It comes back `:uncounted` for the same
  # reason a token-capped worker does (see `unfinished_error/2`): running out of
  # clock is a fact about the worker, not a mistake by the parent. The observer (Coordinator) has been
  # accumulating the same todos and conclusions all along, so the digest is
  # rebuilt from there and handed back the way the `error_max_turns` path
  # already does. Live, one worker was killed at its 30 minute mark after 19
  # iterations and 555k input tokens, and returned literally nothing; the
  # orchestrator re-delegated the same ground twice.
  defp timed_out(ctx, sub_id, timeout, queued_ms, worker_cwd) do
    spent = describe_budget(timeout, queued_ms)

    learned =
      [progress_digest(ctx, sub_id), journal_footer(ctx, sub_id, worker_cwd)]
      |> Enum.reject(&is_nil/1)

    case learned do
      [] ->
        notify_failure(ctx, sub_id, "timed out after #{spent} — no progress recorded")

        {:error, :uncounted,
         "worker timed out after #{spent} with no progress recorded. " <>
           "Re-delegate a smaller slice, or finish without it."}

      parts ->
        body = Enum.join(parts, "\n")
        notify_failure(ctx, sub_id, "timed out after #{spent}:\n#{body}")

        {:error, :uncounted,
         "worker timed out after #{spent}. " <>
           "What it learned before stopping:\n#{body}\n" <>
           "Re-delegate a narrower slice building on those findings, or finish without it."}
    end
  end

  # `ExAthena.Loop.run/2` returns `{:error, reason}` from one place only: the
  # `with` over `build_initial_state/2` and `mode.init/1`, before the first
  # iteration. So this branch means the worker never ran a turn — an unusable
  # tool spec, mode, or provider. There is no journal and no digest to hand
  # back, because nothing happened.
  #
  # And unlike the other three, this one stays COUNTED. A setup failure is
  # deterministic: re-delegating the same brief reproduces it exactly, which is
  # the fault the mistake counter exists to stop (the same line
  # `unfinished_error/2` draws). What it owed the parent was a sentence it can
  # act on instead of an inspected tuple.
  defp never_started(ctx, sub_id, reason) do
    why = describe_reason(reason)
    notify_failure(ctx, sub_id, "never started: #{why}")

    {:error,
     "worker never started (#{why}) — it ran no turns, so there is nothing to " <>
       "build on. This is a setup fault, not a task failure: fix the spawn " <>
       "(agent, tools, provider) or do the work yourself. Re-delegating the " <>
       "same brief fails the same way."}
  end

  # A worker whose PROCESS died loses exactly what a brutal-killed one loses —
  # its `Result`, and with it every finding — so it is handed back the same
  # way: the Coordinator's observation where one is attached, the journal
  # always, and `:uncounted`.
  #
  # Uncounted because a crash is a fact about the worker, not a mistake by the
  # parent, the same argument `timed_out/5` and `unfinished_error/2` already
  # make. The counter is not what bounds a parent that keeps re-spawning a
  # brief that reliably kills its worker: `ExAthena.Agents.Quota` claims one
  # slot per spawn and never releases it, so a crash loop runs out of workers
  # (24 by default) and then meets a refusal that is uncounted once and
  # COUNTED every time after (`quota_refusal/1`).
  # `ExAthena.Agents.Deadline` bounds it in time on the same terms.
  defp crashed(ctx, sub_id, reason, worker_cwd) do
    died = describe_reason(reason)

    learned =
      [progress_digest(ctx, sub_id), journal_footer(ctx, sub_id, worker_cwd)]
      |> Enum.reject(&is_nil/1)

    case learned do
      [] ->
        notify_failure(ctx, sub_id, "crashed (#{died}) — no progress recorded")

        {:error, :uncounted,
         "worker crashed (#{died}) with no progress recorded. " <>
           "Re-delegate a smaller slice, or finish without it."}

      parts ->
        body = Enum.join(parts, "\n")
        notify_failure(ctx, sub_id, "crashed (#{died}):\n#{body}")

        {:error, :uncounted,
         "worker crashed (#{died}). " <>
           "What it produced before dying:\n#{body}\n" <>
           "Re-delegate a narrower slice building on those findings, or finish without it."}
    end
  end

  # An exit reason carries the stacktrace that caused it, which is longer than
  # every other fact in the message put together. The parent needs the class of
  # failure, not the frames — the frames are in the sidechain transcript.
  # Flattened to one line so it cannot be mistaken for the message's own
  # structure.
  defp describe_reason(reason) do
    text = reason |> Exception.format_exit() |> String.replace("\n", " ")

    if String.length(text) > @failure_reason_chars,
      do: String.slice(text, 0, @failure_reason_chars) <> "…",
      else: text
  end

  # The one thing a brutal kill cannot destroy: the worker wrote this as it
  # worked. The Coordinator's observation above is prose about the work and
  # exists only on web runs; this is the evidence, and it exists everywhere.
  # Rendered through Provenance so a dead worker's facts reach the parent in
  # exactly the format a live one's do.
  defp journal_footer(ctx, sub_id, worker_cwd) do
    records = ctx |> journal_path(sub_id) |> Journal.read()

    ExAthena.Provenance.footer(Journal.provenance_events(records),
      cwd: worker_cwd,
      sizes: Journal.sizes(records)
    )
  end

  # Journalling is an observation wrapped around whatever callback the spawn
  # already had — the Coordinator's per-agent sink when one is attached, the
  # tool_ui forwarder when not. Both are wrapped, because the loop reaches the
  # worker through `:on_event` and the worker's own tools reach it through
  # `assigns`.
  defp install_journal(sub_opts, ctx, sub_id) do
    path = journal_path(ctx, sub_id)
    opts = [cwd: worker_cwd(sub_opts, ctx)]
    assigns = Keyword.get(sub_opts, :assigns, %{})

    sub_opts
    |> Keyword.update(
      :on_event,
      Journal.compose(nil, path, opts),
      &Journal.compose(&1, path, opts)
    )
    |> Keyword.put(
      :assigns,
      Map.put(assigns, :on_event, Journal.compose(assigns[:on_event], path, opts))
    )
  end

  defp journal_path(ctx, sub_id) do
    Journal.path(ctx.cwd || File.cwd!(), ctx.session_id || "unknown", sub_id)
  end

  # The worker's prose, one line per turn, written while the worker is alive.
  # Wrapped the same way the journal is and for the same reason: `:on_event`
  # carries the host's callback, `assigns[:on_event]` carries the one tools
  # emit through, and a worker whose text never reached disk is a worker whose
  # report cannot be rebuilt (issue 251).
  defp install_transcript(sub_opts, ctx, sub_id) do
    path = transcript_path(ctx, sub_id)
    assigns = Keyword.get(sub_opts, :assigns, %{})

    sub_opts
    |> Keyword.update(
      :on_event,
      Transcript.compose(nil, path),
      &Transcript.compose(&1, path)
    )
    |> Keyword.put(
      :assigns,
      Map.put(assigns, :on_event, Transcript.compose(assigns[:on_event], path))
    )
  end

  defp transcript_path(ctx, sub_id) do
    Transcript.path(ctx.cwd || File.cwd!(), ctx.session_id || "unknown", sub_id)
  end

  # Build the report from the worker's transcript; fall back to its own words.
  #
  # Returns `{text, fallback_reason}` — `fallback_reason` is nil when the
  # summariser wrote the report, and the reason it did not otherwise. A worker
  # is never left with nothing to hand up: a summariser that errors, times out
  # or returns blank is a runtime problem, and making the parent pay for it by
  # receiving no report at all is how re-delegation loops start.
  #
  # `:disabled` and `:no_transcript` are not failures and carry no notice.
  # The first is a deliberate setting; the second means the worker produced no
  # prose at all, in which case its own text is everything there is.
  defp summarised_report(own_text, ctx, sub_id, sub_opts) do
    if summarise?(sub_opts) do
      case Summariser.summarise(transcript_path(ctx, sub_id), sub_opts) do
        {:ok, report} -> {report, nil}
        # Nothing to summarise: the worker wrote no prose, or transcripts are
        # off. Its own text is everything there is, and no notice is owed.
        {:error, :no_transcript} -> {own_text, nil}
        {:error, reason} -> {own_text, reason}
      end
    else
      {own_text, nil}
    end
  end

  # Per-spawn override first (hosts and tests), then the global setting.
  defp summarise?(sub_opts) do
    case Keyword.fetch(sub_opts, :summarise_reports) do
      {:ok, value} -> value not in [false, 0]
      :error -> Tuning.get(:agents, :summarise_reports, 1) not in [false, 0]
    end
  end

  defp prepend_summariser_notice(text, nil, _sub_id), do: text

  defp prepend_summariser_notice(text, reason, sub_id) do
    "[the summariser did not run (#{describe_reason(reason)}), so this is the " <>
      "worker's own last message rather than a report built from its whole run. " <>
      "Its transcript is on disk: read_worker_report with " <>
      ~s(subagent_id: "#{sub_id}" and source: "transcript".]\n\n) <> text
  end

  # Naming the queue time keeps the orchestrator from reading a slow worker as
  # a stuck one: on a single-slot provider a worker can burn most of an hour of
  # wall clock without being given the chance to do anything wrong.
  defp describe_budget(timeout, queued_ms) when queued_ms > 0,
    do: "#{timeout}ms of working time (plus #{queued_ms}ms queued for a provider slot)"

  defp describe_budget(timeout, _queued_ms), do: "#{timeout}ms"

  defp progress_digest(ctx, sub_id) do
    with reader when is_function(reader, 1) <-
           Map.get(ctx.assigns || %{}, :agent_progress_reader),
         {:ok, %AgentInfo{todos: todos, conclusions: conclusions} = info} <- reader.(sub_id),
         true <- todos != [] or conclusions != [] do
      conclusions_digest(info)
    else
      _ -> nil
    end
  end

  # `Supervisor.stop/3` with `:normal` so the exit signal travelling back up
  # our link is one a non-trapping caller ignores. The supervisor is linked to
  # us and we are alive, so a dead one is not a fault worth crashing over —
  # same reasoning as the client-side guards elsewhere, and not a callback body
  # swallowing a genuine failure.
  defp stop_subtree(pid) do
    Supervisor.stop(pid, :normal)
  catch
    :exit, :noproc -> :ok
    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] -> :ok
  end

  defp put_deadline(sub_opts, deadline, counter, started_at) do
    assigns =
      sub_opts
      |> Keyword.get(:assigns, %{})
      |> Deadline.install(deadline, counter, started_at)

    Keyword.put(sub_opts, :assigns, assigns)
  end

  # Killed/crashed workers never emit their own {:done} — without this the
  # Overview row stays RUNNING until the whole run ends.
  defp notify_failure(ctx, sub_id, text) do
    case Map.get(ctx.assigns || %{}, :agent_event_sink) do
      sink when is_function(sink, 2) ->
        sink.(sub_id, {:result_note, text})
        sink.(sub_id, {:done, %ExAthena.Result{finish_reason: :error_during_execution}})

      _ ->
        :ok
    end
  end

  defp maybe_put(kw, _key, nil), do: kw
  defp maybe_put(kw, key, value), do: Keyword.put(kw, key, value)

  # ── Parent guardrail inheritance (issue #130) ─────────────────────
  #
  # SECURITY INVARIANT: a child may be NARROWER than its parent but never
  # MORE privileged. Agent definitions and model-supplied args can restrict
  # a worker further; nothing they say can escape the parent's confinement
  # roots, tool deny/allow lists, approval callback, phase, or PreToolUse
  # deny hooks. Concretely:
  #
  #   * allowed_roots — a confined parent confines every child. A requested
  #     root survives only if it lies inside a parent root (intersection);
  #     otherwise the child gets the parent's roots verbatim. (The child
  #     loop still cwd-anchors its roots, so a worktree-isolated child can
  #     reach its own worktree — that is the one deliberate widening, and it
  #     is host-controlled, never model-controlled.) The parent's
  #     confine_mode is inherited with it: an :enforced parent always spawns
  #     :enforced children (fail-closed bash on helperless hosts, issue
  #     #135); only a :best_effort parent propagates :best_effort.
  #   * disallowed_tools — union of parent's and child's (deny always wins).
  #   * allowed_tools — intersection when both exist; parent's when only the
  #     parent has one.
  #   * can_use_tool — inherited unless the HOST already supplied one via
  #     spawn_agent_opts (the host is trusted; the model cannot set this).
  #   * phase — clamped to the more restrictive of parent's and requested
  #     (see Permissions.most_restrictive_phase/2). A :plan parent can only
  #     spawn :plan children; a definition may still narrow (:default parent
  #     → :plan child).
  #   * hooks — ONLY the parent's PreToolUse groups are inherited (they are
  #     part of the permission gate). Other hook events are deliberately NOT
  #     inherited: they may assume parent context (Stop hooks persisting
  #     parent session state, SessionEnd cleanup, …). Hosts wanting full
  #     hook inheritance can pass a hooks table in spawn_agent_opts.
  defp inherit_guardrails(sub_opts, ctx) do
    assigns = ctx.assigns || %{}
    parent_perms = Map.get(assigns, :run_permissions) || %{}

    sub_opts
    |> inherit_confinement(ctx.allowed_roots, Map.get(ctx, :confine_mode, :enforced))
    |> clamp_phase(ctx.phase)
    |> union_disallowed(parent_perms[:disallowed_tools])
    |> intersect_allowed(parent_perms[:allowed_tools])
    |> inherit_can_use_tool(parent_perms[:can_use_tool])
    |> inherit_pre_tool_hooks(Map.get(assigns, :hooks) || %{})
  end

  defp inherit_confinement(sub_opts, nil, _parent_mode), do: sub_opts

  defp inherit_confinement(sub_opts, parent_roots, parent_mode) do
    requested =
      sub_opts
      |> Keyword.get(:allowed_roots)
      |> List.wrap()
      |> Enum.map(&Path.expand/1)
      |> Enum.filter(&ExAthena.ToolContext.within_roots?(&1, parent_roots))

    roots = if requested == [], do: parent_roots, else: requested

    sub_opts = Keyword.put(sub_opts, :allowed_roots, roots)

    # The mode is host policy, clamped: an :enforced parent never spawns a
    # :best_effort child (that would widen — unconfined bash on helperless
    # hosts); a :best_effort parent propagates its own opt-in so children
    # keep working on the same host. `:confine` here only conveys the mode —
    # roots are already fixed above.
    case parent_mode do
      :best_effort -> Keyword.put(sub_opts, :confine, :best_effort)
      _ -> Keyword.delete(sub_opts, :confine)
    end
  end

  defp clamp_phase(sub_opts, parent_phase) do
    requested = Keyword.get(sub_opts, :phase, parent_phase)

    Keyword.put(
      sub_opts,
      :phase,
      ExAthena.Permissions.most_restrictive_phase(requested, parent_phase)
    )
  end

  defp union_disallowed(sub_opts, nil), do: sub_opts

  defp union_disallowed(sub_opts, parent_list) when is_list(parent_list) do
    merged =
      sub_opts
      |> Keyword.get(:disallowed_tools)
      |> List.wrap()
      |> Kernel.++(parent_list)
      |> Enum.uniq()

    Keyword.put(sub_opts, :disallowed_tools, merged)
  end

  defp intersect_allowed(sub_opts, nil), do: sub_opts

  defp intersect_allowed(sub_opts, parent_list) when is_list(parent_list) do
    child =
      case Keyword.get(sub_opts, :allowed_tools) do
        nil -> parent_list
        list when is_list(list) -> Enum.filter(list, &(&1 in parent_list))
      end

    Keyword.put(sub_opts, :allowed_tools, child)
  end

  defp inherit_can_use_tool(sub_opts, nil), do: sub_opts

  defp inherit_can_use_tool(sub_opts, fun) when is_function(fun, 3),
    do: Keyword.put_new(sub_opts, :can_use_tool, fun)

  defp inherit_pre_tool_hooks(sub_opts, parent_hooks) do
    case Map.get(parent_hooks, :PreToolUse) do
      groups when is_list(groups) and groups != [] ->
        child_hooks = Keyword.get(sub_opts, :hooks) || %{}
        merged = Map.update(child_hooks, :PreToolUse, groups, &(&1 ++ groups))
        Keyword.put(sub_opts, :hooks, merged)

      _ ->
        sub_opts
    end
  end

  # In strict mode, every omitted brief field gets a runtime default so the
  # worker contract stays complete without forcing a small model to produce
  # every field. The objective falls back to the prompt itself.
  defp fill_brief_defaults(args, ctx) do
    if Map.get(ctx.assigns || %{}, :strict_spawn, false) do
      args =
        if blank?(Map.get(args, "objective")) do
          Map.put(args, "objective", truncate_result(Map.get(args, "prompt", ""), 200))
        else
          args
        end

      Enum.reduce(@brief_defaults, args, fn {field, default}, acc ->
        if blank?(Map.get(acc, field)), do: Map.put(acc, field, default), else: acc
      end)
    else
      args
    end
  end

  defp blank?(nil), do: true
  defp blank?(s) when is_binary(s), do: String.trim(s) == ""
  defp blank?(_), do: false

  # Fold the brief into the worker's opening message so it is self-contained.
  defp compose_worker_prompt(prompt, args, cwd) do
    brief =
      @brief_fields
      |> Enum.map(fn f -> {f, Map.get(args, f)} end)
      |> Enum.reject(fn {_f, v} -> blank?(v) end)
      |> Enum.map_join("\n", fn {f, v} ->
        "#{f |> String.replace("_", " ") |> String.capitalize()}: #{v}"
      end)

    # Pin the worker to the folder it really starts in — paths in the brief
    # are relative to it, and the worker must never wander elsewhere. That is
    # the run's named folder when the orchestrator set one, so the brief never
    # names a second place.
    brief = append_cwd_line(brief, cwd)

    composed =
      if brief == "" do
        prompt
      else
        prompt <> "\n\n## Task brief\n" <> brief
      end

    composed <> dictated_code_note(prompt)
  end

  # An orchestrator holds no read tools by design, yet it can still dictate a
  # full implementation into the brief — and a worker that types it in verbatim
  # means nobody with eyes on the file ever evaluated the code. Rather than
  # forbid it (sometimes the parent genuinely knows the change), turn the
  # typist into a reviewer.
  @dictated_code_lines 8

  # Whether a brief carries a dictated implementation rather than an outcome:
  # code a parent wrote into a brief may have been composed without seeing the
  # target file, so the worker is told to reconcile it.
  defp dictated_code?(prompt),
    do:
      fenced_code_lines(prompt) >= Tuning.get(:agents, :dictated_code_lines, @dictated_code_lines)

  defp dictated_code_note(prompt) do
    if dictated_code?(prompt) do
      "\n\n## About the code in this brief\n" <>
        "The code above was written by an orchestrator that has NOT read the " <>
        "target files. Treat it as a PROPOSAL, not a patch: read the real file " <>
        "first, reconcile the suggestion against what is actually there, and " <>
        "implement what is correct. Report every place the suggestion did not " <>
        "fit — a mismatch is a finding the orchestrator needs, not a detail to " <>
        "smooth over."
    else
      ""
    end
  end

  defp fenced_code_lines(prompt) when is_binary(prompt) do
    ~r/```[^\n]*\n(.*?)```/s
    |> Regex.scan(prompt, capture: :all_but_first)
    |> List.flatten()
    |> Enum.map(&(&1 |> String.split("\n", trim: true) |> length()))
    |> Enum.sum()
  end

  defp fenced_code_lines(_), do: 0

  # Orchestrating parents (see Loop's :subagent_prompt_suffix opt) append a
  # worker contract to every sub-agent's system prompt.
  defp apply_prompt_suffix(sub_opts, %{assigns: %{subagent_prompt_suffix: suffix}})
       when is_binary(suffix) and suffix != "" do
    case Keyword.get(sub_opts, :system_prompt) do
      nil -> Keyword.put(sub_opts, :system_prompt, suffix)
      existing -> Keyword.put(sub_opts, :system_prompt, existing <> "\n\n" <> suffix)
    end
  end

  defp apply_prompt_suffix(sub_opts, _ctx), do: sub_opts

  # Per-agent attribution (see ExAthena.Orchestrator.Coordinator): when the
  # parent run carries an :agent_event_sink, the sub-loop's events flow
  # through it tagged with this sub_id — its own on_event, its own
  # todo_writer, and an :agent_meta enrichment (name, linked todo, parent id,
  # depth). The sink is KEPT (not deleted) so a nested grandchild's events
  # still reach the top-level coordinator; on_event/todo_writer are re-tagged
  # at each level so attribution stays correct. `current_agent_id` records who
  # this child is, so ITS children can name it as their parent.
  defp attribute_events(
         sub_opts,
         sub_id,
         %{assigns: %{agent_event_sink: sink}} = ctx,
         args,
         agent_def,
         child_depth
       )
       when is_function(sink, 2) do
    sink.(
      sub_id,
      {:agent_meta,
       %{
         prompt: Map.get(args, "prompt"),
         name: agent_def && agent_def.name,
         linked_todo: Map.get(args, "todo"),
         parent_id: Map.get(ctx.assigns, :current_agent_id, :main),
         depth: child_depth
       }}
    )

    tagged_on_event = fn event -> sink.(sub_id, event) end

    todo_writer = fn todos ->
      sink.(sub_id, {:todos, todos})
      :ok
    end

    sub_assigns =
      ctx.assigns
      |> Map.put(:on_event, tagged_on_event)
      |> Map.put(:todo_writer, todo_writer)
      |> Map.put(:agent_depth, child_depth)
      |> Map.put(:current_agent_id, sub_id)

    sub_opts
    |> Keyword.put(:on_event, tagged_on_event)
    |> Keyword.put(:assigns, sub_assigns)
  end

  defp attribute_events(sub_opts, sub_id, ctx, _args, _agent_def, child_depth) do
    sub_assigns =
      (ctx.assigns || %{})
      |> Map.put(:agent_depth, child_depth)
      |> Map.put(:current_agent_id, sub_id)

    Keyword.put(sub_opts, :assigns, sub_assigns)
  end

  defp deliverable_text(%ExAthena.Result{deliverable: d}) when is_binary(d) and d != "", do: d
  defp deliverable_text(_), do: nil

  # The worker's report when it called `finish` with a `deliverable` — handed
  # to the parent as written, with no summariser pass (issue 263).
  #
  # Worker `subagent_B-g8CXaN` fetched an issue, said "Fetched successfully."
  # and put the issue itself in its deliverable. The parent received the
  # summariser's honest account of a two-word transcript, read the transcript,
  # and re-spawned the same todo.
  #
  # The line is drawn at the `deliverable` ARGUMENT, not at "the worker said
  # something". Issue 251 is the reason: a worker's last words are a
  # conversation's tail, and a 545-character self-summary claiming a report it
  # never wrote passes any "substantial enough" test one could write. What is
  # different here is not the length but the shape — a payload the worker
  # packaged for its caller through a tool whose schema calls it "the primary
  # output". `Result.text` never qualifies, at any length, and neither does
  # `finish`'s `summary` argument, which its own schema calls "a brief
  # human-readable description of what was accomplished".
  #
  # No summariser pass is added on top either. The provenance footer below
  # already carries the checkable "what it did along the way" — the files it
  # changed and the commands it ran — and the transcript is on disk for
  # `read_worker_report`. A model run per spawn to narrate that would buy
  # prose, not facts.
  defp finish_deliverable(
         %ExAthena.Result{finish_reason: :submitted, deliverable_source: :deliverable} = result
       ) do
    case deliverable_text(result) do
      nil -> nil
      text -> if blank?(text), do: nil, else: text
    end
  end

  defp finish_deliverable(_result), do: nil

  defp append_cwd_line(brief, cwd) when is_binary(cwd) and cwd != "" do
    line =
      "Working directory: #{cwd} — all paths are relative to this project; never work outside it."

    if brief == "", do: line, else: brief <> "\n" <> line
  end

  defp append_cwd_line(brief, _cwd), do: brief

  # How an unfinished worker reaches the parent.
  #
  # Always a tool ERROR: the parent has to know it lost the step and re-plan,
  # and returning the worker's (usually empty) text as a success left the
  # orchestrator blind to the failure.
  #
  # But a worker that ran out of BUDGET is a fact about that worker, not a
  # mistake by the parent, so it comes back `:uncounted` — read by the model,
  # not scored by the loop (see `ExAthena.Tool`'s execute contract). Session
  # 5906635b743d died on `error_consecutive_mistakes` after three workers were
  # cut off, with all four of its deliverables already complete on disk;
  # its run had `max_iterations: :infinity`, so that counter was the only
  # turn-based guard it had.
  #
  # A worker that hallucinated, went in circles, or could not produce parseable
  # output keeps counting: re-delegating the same brief reproduces the fault,
  # which is exactly what the counter is for. See
  # `ExAthena.Loop.Terminations.budget_exhaustion?/1` for why this is not
  # `category/1 == :capacity`.
  defp unfinished_error(:error_context_window_exceeded = finish_reason, digest) do
    {:error, :uncounted,
     "worker stopped on its budget (#{finish_reason}): its next request no longer fits " <>
       "the model's context window, even after compacting. It did not fail at the task. " <>
       "What it learned before stopping:\n#{digest}\n" <>
       "Re-delegate a SMALLER slice building on those findings, or finish without it."}
  end

  defp unfinished_error(finish_reason, digest) do
    if Terminations.budget_exhaustion?(finish_reason) do
      {:error, :uncounted,
       "worker stopped on its budget (#{finish_reason}) before reporting — " <>
         "it did not fail at the task, it ran out of room. " <>
         "What it learned before stopping:\n#{digest}\n" <>
         "Re-delegate a SMALLER slice building on those findings, or finish without it."}
    else
      {:error,
       "worker did not finish (#{finish_reason}). " <>
         "What it learned before stopping:\n#{digest}\n" <>
         "Re-delegate with a narrower or clearer brief, building on those findings."}
    end
  end

  # Salvage an unfinished worker's learnings: its conclusions ledger (and
  # any final text) as a compact digest the orchestrator can build on.
  # Structured handoff so the retry skips finished work: completed and
  # remaining sub-todos, plus the worker's STATED findings (derived
  # "ran bash" noise only as a last resort).
  # Accepts either the worker's own Result or the Coordinator's observation of
  # it — the latter is all that survives when the worker was killed mid-flight.
  defp conclusions_digest(%ExAthena.Result{} = sub_result),
    do: digest(sub_result.todos, sub_result.conclusions, sub_result.text)

  defp conclusions_digest(%AgentInfo{} = info),
    do: digest(info.todos, info.conclusions, nil)

  defp digest(todos, conclusions, raw_text) do
    {completed, remaining} =
      Enum.split_with(todos, fn t ->
        (t["status"] || t[:status]) in ["completed", :completed]
      end)

    text = String.trim(raw_text || "")

    sections =
      [
        section("Completed", completed, "✔"),
        section("Remaining", remaining, "◻"),
        findings_section(conclusions),
        if(text != "", do: truncate_result(text, 300))
      ]
      |> Enum.reject(&is_nil/1)

    case sections do
      [] -> "(nothing recorded)"
      _ -> Enum.join(sections, "\n")
    end
  end

  # A worker that recorded only intentions must not have them handed on as
  # facts. Live, a timed-out worker's handoff read "Findings: - Let me check
  # how the response body is parsed - Let me check how the response body is
  # decoded" — three intentions under a heading claiming findings, passed to
  # whoever picked the step up next. The conclusion protocol asks for findings
  # ("state findings, not intentions"); when the model did not comply, say so.
  defp findings_section(conclusions) do
    keep = Tuning.get(:agents, :digest_findings, @default_digest_findings)

    case Enum.filter(conclusions, &(&1.source == :stated)) do
      [] ->
        case Enum.take(conclusions, -keep) do
          [] ->
            nil

          leads ->
            "No stated findings — the worker recorded only intentions. " <>
              "Treat these as leads, not facts:\n" <> bullets(leads)
        end

      stated ->
        "Findings:\n" <> bullets(Enum.take(stated, -keep))
    end
  end

  defp bullets(entries), do: Enum.map_join(entries, "\n", &"- #{&1.text}")

  defp section(_label, [], _marker), do: nil

  defp section(label, todos, marker) do
    items = Enum.map_join(todos, " ", fn t -> "#{marker} #{t["content"] || t[:content]}" end)
    "#{label}: #{items}"
  end

  @doc """
  Cap a worker's report, saying so when it cuts.

  A bare "…" told the orchestrator nothing: 15% of live reports were being
  silently clipped, and it responded by re-requesting whole files (one run
  spent 6 of 28 spawns on "report the FULL contents of…"). Naming the loss
  lets it ask for the missing part instead of the whole thing again.

  With a `subagent_id`, the notice names the exact `read_worker_report` call
  that returns the rest. Without one it can only describe the loss: the old
  wording, "ask for the specific part you still need", was an instruction the
  model had no tool to follow, and a worker whose report is truncated is
  usually gone by the time the parent reads it.
  """
  @spec truncate_result(String.t(), pos_integer() | any(), String.t() | nil) :: String.t()
  def truncate_result(text, max, subagent_id \\ nil)

  def truncate_result(text, max, subagent_id) when is_integer(max) and max > 0 do
    len = String.length(text)

    if len > max do
      String.slice(text, 0, max) <>
        "\n\n[report truncated — #{max} of #{len} characters shown. " <>
        recovery_hint(subagent_id, max) <> "]"
    else
      text
    end
  end

  def truncate_result(text, _max, _subagent_id), do: text

  defp recovery_hint(subagent_id, max) when is_binary(subagent_id) do
    "The full report is on disk: call " <>
      ~s|read_worker_report with subagent_id: "#{subagent_id}", from: #{max} | <>
      "to continue from here. Do NOT re-run the worker."
  end

  defp recovery_hint(_subagent_id, _max),
    do: "Ask for the specific part you still need; do not re-request the whole thing."

  # The worker's report is prose it wrote about itself, so it can claim work it
  # never did ("the app compiles cleanly" for a run that never built anything).
  # This appends what the worker's own tool calls prove — nothing for a purely
  # read-only worker, so explorers stay noise-free.
  #
  # `cwd` is the WORKER's directory, not ours: it is what its relative paths
  # resolve against, and what Provenance stats to turn "wrote a file" into
  # "wrote 85043 bytes". For a `:worktree` worker that directory is already
  # gone by the time we get here (`finalize_isolation/1` runs above the result
  # branches), and the footer says so rather than dropping the path.
  defp append_provenance(text, sub_result, cwd)

  defp append_provenance(text, %ExAthena.Result{messages: messages}, cwd)
       when is_list(messages) do
    case messages |> ExAthena.Provenance.events() |> ExAthena.Provenance.footer(cwd: cwd) do
      nil -> text
      footer -> String.trim_trailing(text) <> "\n\n" <> footer
    end
  end

  defp append_provenance(text, _sub_result, _cwd), do: text

  # Host overrides and worktree isolation both land in sub_opts[:cwd]; a plain
  # in-process worker inherits ours.
  defp worker_cwd(sub_opts, ctx), do: Keyword.get(sub_opts, :cwd) || ctx.cwd

  # Worker iteration caps chosen by the model are floored at the default —
  # live testing showed an orchestrator starving its worker with
  # max_iterations: 5 (the worker died at error_max_turns mid-task) — and
  # capped at `agents.max_requested_iterations` (0 = no ceiling; a ceiling
  # under the floor acts as the floor; a bad value falls back to the default): with no token
  # total, a model asking for 10_000 turns would otherwise be stopped only by
  # the worker's clock. A top-level run's :infinity never passes here.
  defp worker_iterations(n) when is_integer(n) do
    floor = Tuning.get(:agents, :max_iterations, @default_max_iterations)

    case Tuning.get(:agents, :max_requested_iterations, @default_max_requested_iterations) do
      0 -> max(n, floor)
      ceiling when is_integer(ceiling) and ceiling > 0 -> max(floor, min(n, ceiling))
      _bad -> max(floor, min(n, @default_max_requested_iterations))
    end
  end

  defp worker_iterations(_), do: Tuning.get(:agents, :max_iterations, @default_max_iterations)

  # Pass names through; the loop resolves names → modules. Filter out the
  # meta tools (runaway recursion) AND any name that isn't a known tool —
  # models invent shell-command names ("ls", "tree") which used to raise in
  # the sub-loop's tool resolution and crash the worker. An empty result
  # falls back to nil (inherit the default toolset).
  # Default worker toolset = all builtins MINUS the loop-control tools:
  # Effective worker toolset.
  #
  # The agent definition's declared `tools` are the CEILING — a restricted
  # agent (e.g. `explore`, read-only) must stay restricted, so we never widen
  # past what it declared. A model-supplied `tools` arg may NARROW within that
  # ceiling but can never add a tool the agent isn't allowed. With no agent
  # definition (plain spawn), the ceiling is the full builtin set.
  #
  # Control tools (`plan_mode` / `spawn_agent` / `read_worker_report`) are never
  # inherited from the ceiling. `todo_write` is always granted (worker
  # contract). `spawn_agent` is granted only when the child is allowed to nest
  # further (depth < cap), so any worker can delegate sub-tasks until the
  # ceiling — see the depth rail. `read_worker_report` rides with it: it answers
  # "what did MY worker say", so it is useless to a leaf that has no workers and
  # is only schema noise in its prompt.
  defp resolve_tools(requested, declared, child_can_nest?) do
    known = ExAthena.Tools.builtins() |> MapSet.new(& &1.name())
    all = Enum.map(ExAthena.Tools.builtins(), & &1.name())

    ceiling = if is_list(declared), do: declared, else: all

    selected =
      case requested do
        list when is_list(list) -> Enum.filter(list, &(&1 in ceiling))
        _ -> ceiling
      end

    selected
    |> Enum.reject(
      &(&1 in ["plan_mode", "spawn_agent", "read_worker_report", "set_working_folder"])
    )
    |> Enum.filter(&MapSet.member?(known, &1))
    |> maybe_grant("todo_write", true)
    |> maybe_grant("spawn_agent", child_can_nest?)
    |> maybe_grant("read_worker_report", child_can_nest?)
  end

  defp maybe_grant(tools, _name, false), do: tools
  defp maybe_grant(tools, name, true), do: if(name in tools, do: tools, else: tools ++ [name])

  defp max_agent_depth(assigns) do
    Map.get(assigns, :max_agent_depth) ||
      Application.get_env(:ex_athena, :max_agent_depth, @default_max_agent_depth)
  end

  defp emit_event(%{assigns: %{on_event: callback}}, event) when is_function(callback, 1) do
    callback.(event)
    :ok
  end

  defp emit_event(_ctx, _event), do: :ok

  # ── Agent + isolation resolution ──────────────────────────────────

  defp resolve_agent(args, ctx) do
    # Workers ALWAYS run in the parent's project directory. A model-facing
    # cwd arg used to exist here — live testing showed models passing junk
    # paths and workers exploring the wrong project entirely. Host-level
    # overrides via spawn_agent_opts[:cwd] still win (put_new below), then the
    # folder the orchestrator named with `set_working_folder` (validated against
    # `git worktree list`), then the parent's own.
    base_opts =
      (ctx.assigns[:spawn_agent_opts] || [])
      |> Keyword.put_new_lazy(:cwd, fn -> RunFolder.get(ctx.assigns) || ctx.cwd end)

    case Map.get(args, "agent") do
      nil ->
        {nil, base_opts}

      name when is_binary(name) ->
        agents = Map.get(ctx.assigns || %{}, :agents) || Agents.discover(ctx.cwd)

        case Agents.fetch(agents, name) do
          {:ok, def} -> {def, Agents.apply_to_opts(def, base_opts)}
          {:error, :not_found} -> {nil, base_opts}
        end
    end
  end

  # The worker's own tools (`read_summary`, `web_fetch`, `spawn_agent`) call
  # the model named in its assigns, which still hold the chat's provider. A
  # worker on a local provider reads files for its model alone, so those calls
  # go to that provider too.
  defp keep_local_calls_local(sub_opts) do
    if Config.default_base_url(sub_opts[:provider]) do
      own = Keyword.take(sub_opts, @provider_keys)

      Keyword.update!(sub_opts, :assigns, fn assigns ->
        inherited = Map.get(assigns, :spawn_agent_opts) || []
        kept = Keyword.drop(inherited, @provider_keys)
        Map.put(assigns, :spawn_agent_opts, own ++ kept)
      end)
    else
      sub_opts
    end
  end

  defp apply_isolation(nil, opts, _ctx), do: {opts, nil}

  defp apply_isolation(def, opts, ctx) do
    case Worktree.resolve(def, ctx.cwd, ctx.session_id || "session") do
      {:worktree, info} ->
        {Keyword.put(opts, :cwd, info.path), {:worktree, info}}

      {:in_process, reason} ->
        {opts, {:in_process, reason}}
    end
  end

  defp finalize_isolation({:worktree, info}) do
    case Worktree.finalize(info) do
      {:kept, kept} -> {:worktree_kept, kept}
      {:removed, removed} -> {:worktree_removed, removed}
      {:error, reason} -> {:worktree_error, Map.put(info, :reason, reason)}
    end
  end

  defp finalize_isolation(other), do: other

  defp subagent_ui(sub_id, sub_result, isolation) do
    payload = %{
      subagent_id: sub_id,
      iterations: Map.get(sub_result, :iterations),
      tool_calls_made: Map.get(sub_result, :tool_calls_made),
      cost_usd: Map.get(sub_result, :cost_usd),
      duration_ms: Map.get(sub_result, :duration_ms),
      isolation: isolation
    }

    %{kind: :subagent, payload: payload}
  end
end
