defmodule ExAthena.Loop do
  @moduledoc """
  Agent-loop kernel. Dispatches to a `ExAthena.Loop.Mode` implementation
  and handles everything around it: caps, budget, hooks, counters, events,
  and termination accounting.

  Public entry point: `run/2`, returning `{:ok, %ExAthena.Result{}} |
  {:error, reason}`.

  ## v0.3 breaking change

  The return shape is now an `ExAthena.Result` struct instead of a loose
  map. Every termination — success or error — produces a Result with the
  typed `finish_reason` (see `ExAthena.Loop.Terminations` for the
  enumeration). Callers can dispatch on `Result.category/1`
  (`:success | :retryable | :capacity | :fatal`) instead of pattern-matching
  individual atoms.

  ## Options

    * `:provider` — required. Provider atom (`:ollama`, `:openai`,
      `:claude`, `:mock`, `:req_llm`) or a module implementing
      `ExAthena.Provider`.
    * `:model`, `:system_prompt`, `:messages`, `:temperature`, `:top_p`,
      `:max_tokens`, `:reasoning_effort`, `:stop`, `:timeout_ms`,
      `:tool_choice`, `:response_format`, `:provider_opts`, `:metadata`,
      `:images` —
      forwarded to `ExAthena.Request.new/2`. See `ExAthena.query/2` for
      the `:images` shorthand (inline and URL images).
    * `:tools` — list of modules implementing `ExAthena.Tool` or `:all`
      (default — all builtins). `nil` falls back to `config :ex_athena,
      tools: …`.
    * `:mode` — `:react` (the default) or a module implementing
      `ExAthena.Loop.Mode`. The removed `:plan_and_solve`, `:reflexion` and
      `:orchestrate` return `{:error, {:removed_mode, mode, hint}}`; pick how
      much a chat may do with `:phase` instead (see `ExAthena.Chat.Permission`).
    * `:cwd`, `:phase`, `:assigns` — threaded into every tool's
      `ExAthena.ToolContext`.
    * `:allow_local_hosts` (default `false`) — let `web_fetch` reach
      loopback/private/link-local hosts. By default those are refused (SSRF
      guard) even when the run is unconfined; see
      `ExAthena.Tools.WebFetch`.
    * `:confine`, `:allowed_roots` — workspace confinement (default: off).
      `confine: true` confines the run to `[cwd]`; `allowed_roots: [...]`
      names explicit roots (cwd is always added). Confined filesystem tools
      refuse paths outside the roots and `bash` runs under an OS sandbox
      (`ExAthena.Sandbox`). When no sandbox helper (`sandbox-exec`/`bwrap`)
      exists on the host, confined `bash` **fails closed** — it refuses with
      `{:error, {:sandbox_unavailable, helper}}` rather than silently running
      unconfined. Pass `confine: :best_effort` to accept degradation: `bash`
      then runs unconfined with a logged warning and a telemetry event.
    * `:allowed_tools`, `:disallowed_tools`, `:readonly_tools`,
      `:can_use_tool` — see `ExAthena.Permissions`. `:readonly_tools`
      names extra tools the read-only `:plan` phase may run (merged with
      tools that declare `read_only?/0` / MCP `readOnlyHint`).
    * `:hooks` — see `ExAthena.Hooks`.
    * `:max_iterations` (default 25) — hard iteration cap. Pass `:infinity`
      to disable it (the no-progress guard, mistake counter, and budget cap
      still bound the run).
    * `:max_consecutive_mistakes` (default 3) — counter threshold at
      which the loop terminates with `:error_consecutive_mistakes`.
    * `:max_unproductive_iterations` (default 3) — consecutive-iteration
      cap for detecting loops with no new tool name+args or assistant text.
      Trips `:error_no_progress` before `:error_max_turns` fires. Pass
      `0` to disable the guard.
    * `:max_budget_usd` — optional float. Trips
      `:error_max_budget_usd` when the cost of the run and its sub-agents
      together reaches it. A model without a known price adds no cost (see
      `ExAthena.Agents.Spend`).
    * `:max_input_tokens` — optional integer. Trips
      `:error_max_input_tokens` when the INPUT tokens of the run and its
      sub-agents together reach it.
      Defaults to `config :ex_athena, :loop, max_input_tokens:` (0 =
      uncapped). The cost cap is inert on a local provider, where every call
      is free; this is the rail that bites there.
    * `:tool_timeout_ms` (default 60_000) — per-call timeout for parallel
      tool execution.
    * `:max_concurrency` (default 4) — `Task.async_stream` concurrency
      cap for parallel-safe tool calls in a single iteration.
    * `:inbox` — a zero-arity function returning the texts the person sent
      while the run was going, oldest first, and forgetting them. The loop
      calls it at the start of each turn and once more when the model stops
      with text: each text joins the chat as the person's next turn and emits
      `{:user_message_taken, text}`, and one taken at the stop gives the run
      one more turn. It is never called between a tool call and its result,
      and helpers get none.
    * `:on_event` — `(ExAthena.Loop.Events.t -> term)` callback for
      streaming. Events are flat tuples (`{:content, text}`,
      `{:tool_call, tc}`, `{:tool_result, tr}`, `{:iteration, n}`,
      `{:usage, u}`, `{:error, reason}`, `{:done, Result}`).
    * `:session_id` — stable identifier for this run. Threaded into the
      `ToolContext` and used by hooks / storage / sidechain transcripts.
      Auto-generated when omitted.
    * `:parent_session_id` — when this run is a subagent of another run,
      the parent's `session_id`. `nil` for top-level runs. Used by
      `ExAthena.Sessions.Stores.Jsonl` (PR5) to write subagent
      sidechains and by `ExAthena.Agents` (PR4) to scope worktrees.
    * `:memory` — `:auto` (default — discover `AGENTS.md`/`CLAUDE.md`
      from `cwd` and `~/.config/ex_athena/`), `false` (skip memory
      entirely), or an explicit list of `Message.t()` to prepend.
    * `:skills` — `:auto` (default — discover skills from
      `<cwd>/.exathena/skills/` and `~/.config/ex_athena/skills/`),
      `false` (skip), or an explicit `%{name => %Skill{}}` map.
    * `:preload_skills` — list of skill names whose bodies should be
      activated up-front (skips the round-trip the model would otherwise
      pay through the `skill` tool or the `[skill: name]` sentinel).
      Unlike those two, it also loads a skill marked
      `disable-model-invocation`.

  ## Returns

    * `{:ok, Result.t()}` — ran to termination (possibly with an error
      subtype like `:error_max_turns`; the Result contains the
      classification).
    * `{:error, reason}` — unexpected failure before the loop started
      (e.g. unknown provider, bad tool module).
  """

  alias ExAthena.{
    Budget,
    Config,
    Error,
    Memory,
    Request,
    Result,
    Skills,
    Telemetry,
    Tools,
    Tuning
  }

  alias ExAthena.Agents.Spend
  alias ExAthena.Loop.{Events, Mode, State, Terminations}
  alias ExAthena.Lsp.ImplicitDiagnostics
  alias ExAthena.Messages.Message
  alias ExAthena.Tools.Skill, as: SkillTool
  alias ExAthena.Tuning

  require Logger

  # Window assumed for sizing compaction when the provider reports none.
  @fallback_context_window 128_000

  @default_max_iterations 55
  @default_max_mistakes 3
  @default_max_unproductive_iterations 3
  @default_max_concurrency 4
  @default_tool_timeout_ms 120_000

  @spec run(String.t() | nil, keyword()) :: {:ok, Result.t()} | {:error, term()}
  def run(prompt, opts \\ []) do
    started_at = System.monotonic_time(:millisecond)

    meta =
      Telemetry.genai_meta(
        operation: "invoke_agent",
        provider: Keyword.get(opts, :provider),
        request_model: Keyword.get(opts, :model),
        agent_id: Keyword.get(opts, :agent_id),
        conversation_id: Keyword.get(opts, :conversation_id)
      )

    Telemetry.span([:ex_athena, :loop], meta, fn ->
      with {:ok, state} <- build_initial_state(prompt, opts),
           {:ok, state} <- state.mode.init(state) do
        state |> loop() |> to_result(started_at)
      end
    end)
  end

  # ── Loop body ─────────────────────────────────────────────────────

  defp loop(%State{} = state) do
    state = settle_spend(state)

    cond do
      reason = Map.get(state.meta, :early_halt) ->
        state
        |> Map.put(:halted_reason, reason)
        |> set_finish_reason(:error_halted)

      # :infinity disables the cap — the no-progress guard, mistake counter, budget cap, and the host's stop
      # control bound the run instead.
      is_integer(state.max_iterations) and state.iterations >= state.max_iterations ->
        state
        |> set_finish_reason(:error_max_turns)

      state.consecutive_mistakes >= state.max_consecutive_mistakes ->
        state
        |> set_finish_reason(:error_consecutive_mistakes)

      cost_limit_reached?(state) ->
        state
        |> set_finish_reason(:error_max_budget_usd)

      input_limit_reached?(state) ->
        state
        |> set_finish_reason(:error_max_input_tokens)

      state.max_unproductive_iterations > 0 and
          state.unproductive_iterations >= state.max_unproductive_iterations ->
        snapshot = Enum.take(state.messages, -(state.max_unproductive_iterations * 4))

        %{state | no_progress_snapshot: snapshot}
        |> set_finish_reason(:error_no_progress)

      true ->
        case maybe_compact(state) do
          {:ok, state} ->
            if call_fits?(state) do
              iterate(state)
            else
              terminate_context_window_exceeded(state)
            end

          {:error, reason} ->
            state
            |> Map.put(:halted_reason, reason)
            |> set_finish_reason(:error_compaction_failed)
        end
    end
  end

  # What sub-agents and tools spent since the last check joins the budget here,
  # so the checks below and the `Result` cover the whole tree.
  defp settle_spend(%State{} = state),
    do: %{state | budget: Spend.settle(state.ctx.assigns, state.budget)}

  defp cost_limit_reached?(%State{} = state) do
    Budget.exceeded?(state.budget, state.max_budget_usd) or
      Spend.cost_reached?(state.ctx.assigns)
  end

  defp input_limit_reached?(%State{} = state) do
    Budget.input_exceeded?(state.budget, state.max_input_tokens) or
      Spend.input_reached?(state.ctx.assigns)
  end

  defp iterate(%State{} = state) do
    Events.emit(state.on_event, {:iteration, state.iterations})

    # The inbox is read only once the turn will run: a hook halt leaves its
    # messages there, for the front end to hand back.
    case run_pre_iteration_hook(state) do
      {:halt, reason} ->
        state
        |> Map.put(:halted_reason, reason)
        |> set_finish_reason(:error_halted)

      {:ok, state} ->
        state = take_inbox(state)

        case state.mode.iterate(state) do
          {:continue, new_state} ->
            new_state = update_progress_tracking(state, new_state)
            loop(%{new_state | iterations: new_state.iterations + 1})

          {:halt, new_state} ->
            continue_on_inbox(new_state)

          {:error, :error_prompt_too_long} ->
            handle_prompt_too_long(state)

          {:error, {:error_thinking_starved, info, %State{} = folded_state}} ->
            # The folded state (usage already accumulated) rides on the
            # signal so the starved attempt's token burn stays on the
            # budget across the retry/termination.
            handle_thinking_starved(folded_state, info)

          {:error, reason} ->
            state
            |> Map.put(:halted_reason, reason)
            |> set_finish_reason(:error_during_execution)
        end
    end
  end

  # ── Messages sent while the run goes (issue 323) ─────────────────

  # A message that lands as the chat stops with text starts one more turn,
  # when the run has one left. After a `finish` or an error the message stays
  # in the inbox, for the front end to send again.
  defp continue_on_inbox(%State{} = state) do
    with :stop <- state.meta[:finish_reason],
         true <- turn_left?(state),
         [_ | _] = taken <- drain_inbox(state) do
      state =
        state
        |> append_person_messages(taken)
        |> Map.update!(:meta, &Map.delete(&1, :finish_reason))

      loop(%{state | iterations: state.iterations + 1})
    else
      _ -> state
    end
  end

  defp turn_left?(%State{max_iterations: max, iterations: n}),
    do: not (is_integer(max) and n + 1 >= max)

  defp take_inbox(%State{} = state) do
    case drain_inbox(state) do
      [] -> state
      taken -> append_person_messages(state, taken)
    end
  end

  defp drain_inbox(%State{meta: %{inbox: inbox}}) when is_function(inbox, 0) do
    inbox.()
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
  end

  defp drain_inbox(_state), do: []

  # Each text joins as the person's own turn, and the finish checks treat it
  # as part of the request: they may ask again, and the audit quotes it.
  defp append_person_messages(%State{} = state, texts) do
    Enum.reduce(texts, state, fn text, acc ->
      Events.emit(acc.on_event, {:user_message_taken, text})

      %{
        acc
        | messages: acc.messages ++ [ExAthena.Messages.user(text)],
          meta: Map.update(acc.meta, :later_requests, [text], &(&1 ++ [text])),
          mode_state: ExAthena.Loop.FinishChecks.rearm(acc.mode_state || %{})
      }
    end)
  end

  # The window the provider reports, or nil. Only a window the provider
  # reported can say a call does not fit; the fallback below is a guess.
  defp context_window(%State{capabilities: caps}) do
    case caps do
      %{max_tokens_guess: true} -> nil
      %{max_tokens: n} when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  # Compaction needs some window to size its target against, so it falls back
  # to a guess when the provider reports none. The guess never stops a run.
  defp compaction_window(%State{} = state),
    do: context_window(state) || @fallback_context_window

  # Does the next request fit the model after compaction ran? An unknown
  # window cannot say no.
  defp call_fits?(%State{} = state) do
    case context_window(state) do
      nil ->
        true

      window ->
        ExAthena.Compactor.estimate_tokens(state.messages, system_prompt(state)) < window
    end
  end

  defp terminate_context_window_exceeded(%State{} = state) do
    window = context_window(state)
    tokens = ExAthena.Compactor.estimate_tokens(state.messages, system_prompt(state))

    Logger.warning(
      "loop stopped: the next request is about #{tokens} tokens and does not fit the " <>
        "model's #{window}-token window after compaction"
    )

    state = put_in(state.meta[:error_diagnostic], %{estimated_tokens: tokens, window: window})
    set_finish_reason(state, :error_context_window_exceeded)
  end

  # Reactive recovery on `:error_prompt_too_long`: run the compaction
  # pipeline forcing every stage, then retry the same iteration once.
  # If still too large (or compaction itself failed), terminate with
  # `:error_prompt_too_long` so the caller sees a typed capacity
  # failure rather than a noisy `:error_during_execution`.
  defp handle_prompt_too_long(state) do
    if Keyword.get(reactive_compact_opts(state), :enabled, true) do
      case force_compact(state) do
        {:ok, state} ->
          case state.mode.iterate(state) do
            {:continue, new_state} ->
              new_state = update_progress_tracking(state, new_state)
              loop(%{new_state | iterations: new_state.iterations + 1})

            {:halt, new_state} ->
              continue_on_inbox(new_state)

            {:error, _reason} ->
              state |> set_finish_reason(:error_prompt_too_long)
          end

        {:error, reason} ->
          state
          |> Map.put(:halted_reason, reason)
          |> set_finish_reason(:error_prompt_too_long)
      end
    else
      state |> set_finish_reason(:error_prompt_too_long)
    end
  end

  # Reactive recovery on a starved thinking turn, mirroring
  # `handle_prompt_too_long`: adapt exactly ONE parameter — the per-turn
  # completion cap — and retry the same iteration once. Downstream evidence
  # (issue #194): blind same-budget retries fail identically, while a raised
  # budget succeeds AND finishes faster — a model that can finish stops when
  # done, so the escalated cap is a ceiling, not a spend target. The raised
  # cap persists on the request template for the rest of the run (later
  # turns of the same task face the same reasoning load).
  #
  # If the escalated attempt is still starved — or there is no headroom to
  # escalate into — terminate with the typed `:error_thinking_starved`.
  defp handle_thinking_starved(%State{} = state, info) do
    case escalated_completion_cap(state, info) do
      {:ok, from_cap, new_cap} ->
        Events.emit(
          state.on_event,
          {:max_tokens_escalation,
           %{
             from: from_cap,
             to: new_cap,
             output_tokens: info[:output_tokens],
             reasoning_tokens: info[:reasoning_tokens]
           }}
        )

        state = %{state | request_template: %{state.request_template | max_tokens: new_cap}}

        case state.mode.iterate(state) do
          {:continue, new_state} ->
            new_state = update_progress_tracking(state, new_state)
            loop(%{new_state | iterations: new_state.iterations + 1})

          {:halt, new_state} ->
            continue_on_inbox(new_state)

          {:error, {:error_thinking_starved, info2, %State{} = folded_state}} ->
            terminate_thinking_starved(folded_state, Map.put(info2, :escalated_cap, new_cap))

          {:error, _reason} ->
            # Mirrors handle_prompt_too_long: a different failure during the
            # recovery retry still terminates under the root cause's subtype.
            terminate_thinking_starved(state, Map.put(info, :escalated_cap, new_cap))
        end

      :no_headroom ->
        terminate_thinking_starved(state, info)
    end
  end

  # 4x the starved cap (adapter default 8_192 -> 32_768, the budget the
  # downstream report validated empirically), bounded by context-window
  # headroom: `Capabilities.max_tokens` is the CONTEXT WINDOW while
  # `Request.max_tokens` is the COMPLETION CAP (same key name, opposite
  # meanings) — the escalated cap must leave room for the estimated prompt.
  @completion_escalation_factor 4

  defp escalated_completion_cap(%State{} = state, info) do
    case info[:completion_cap] || state.request_template.max_tokens do
      cap when is_integer(cap) and cap > 0 ->
        context_window = compaction_window(state)

        prompt_tokens =
          ExAthena.Compactor.estimate_tokens(state.messages, system_prompt(state))

        target =
          min(
            cap * Tuning.get(:loop, :completion_escalation_factor, @completion_escalation_factor),
            context_window - prompt_tokens
          )

        if target > cap, do: {:ok, cap, target}, else: :no_headroom

      _ ->
        # No known cap to escalate from (a custom provider signalled
        # starvation without one) — nothing principled to retry with.
        :no_headroom
    end
  end

  # Terminal `:error_thinking_starved`: the message NAMES the token counts
  # (output vs reasoning vs cap) so operators can size the budget instead of
  # guessing at a bare empty-response error. The structured payload also
  # lands on `Result.error_diagnostic`.
  defp terminate_thinking_starved(%State{} = state, info) do
    message =
      "thinking starved: the model spent the completion budget on reasoning and " <>
        "produced no visible output (output_tokens=#{info[:output_tokens] || "unknown"}, " <>
        "reasoning_tokens=#{info[:reasoning_tokens] || "unknown"}, " <>
        "completion_cap=#{info[:completion_cap] || "unknown"}" <>
        case info[:escalated_cap] do
          nil -> ")"
          cap -> ", escalated_cap=#{cap})"
        end

    state = put_in(state.meta[:error_diagnostic], info)

    state
    |> Map.put(:halted_reason, {:thinking_starved, message})
    |> set_finish_reason(:error_thinking_starved)
  end

  defp force_compact(%State{} = state) do
    state = apply_auto_pin(state)
    compactor = compactor_module(state)

    estimate = %{
      tokens: ExAthena.Compactor.estimate_tokens(state.messages, system_prompt(state)),
      max_tokens: compaction_window(state),
      force: true
    }

    if function_exported?(compactor, :run, 3) do
      case compactor.run(state, estimate, force: true) do
        {:compact, new_messages, metadata} ->
          new_budget = Map.get(metadata, :budget, state.budget)
          Events.emit(state.on_event, {:compaction, metadata})
          {:ok, %{state | messages: new_messages, budget: new_budget}}

        :skip ->
          {:ok, state}

        {:error, reason} ->
          {:error, reason}
      end
    else
      # Legacy compactor without `run/3` — fall back to a single compact pass.
      case compactor.compact(state, estimate) do
        {:compact, new_messages, metadata} ->
          new_budget = Map.get(metadata, :budget, state.budget)
          Events.emit(state.on_event, {:compaction, metadata})
          {:ok, %{state | messages: new_messages, budget: new_budget}}

        :skip ->
          {:ok, state}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp apply_auto_pin(%State{meta: meta, messages: messages} = state) do
    case Map.get(meta, :auto_pin) do
      %{tool_names: names} when is_list(names) and names != [] ->
        id_to_name =
          messages
          |> Enum.flat_map(fn
            %Message{role: :assistant, tool_calls: tcs} when is_list(tcs) ->
              Enum.map(tcs, &{&1.id, &1.name})

            _ ->
              []
          end)
          |> Map.new()

        # Build the set of tool_call_ids whose tool name is in the pinned names list.
        # Pinning both the tool-result message AND its paired assistant message prevents
        # Summary from dropping the tool_calls entry and producing an orphaned tool_result.
        matching_ids =
          id_to_name
          |> Enum.filter(fn {_id, name} -> name in names end)
          |> Enum.map(&elem(&1, 0))
          |> MapSet.new()

        new_messages =
          Enum.map(messages, fn
            %Message{role: :tool, tool_results: results} = msg when is_list(results) ->
              if Enum.any?(results, fn tr -> tr.tool_call_id in matching_ids end) do
                %{msg | pin: true}
              else
                msg
              end

            %Message{role: :assistant, tool_calls: tcs} = msg when is_list(tcs) ->
              if Enum.any?(tcs, fn tc -> tc.id in matching_ids end) do
                %{msg | pin: true}
              else
                msg
              end

            msg ->
              msg
          end)

        %{state | messages: new_messages}

      _ ->
        state
    end
  end

  defp reactive_compact_opts(%State{meta: meta}) do
    case Map.get(meta, :reactive_compact) do
      nil -> [enabled: true]
      false -> [enabled: false]
      true -> [enabled: true]
      kw when is_list(kw) -> kw
    end
  end

  # ── Compaction ────────────────────────────────────────────────────

  defp maybe_compact(%State{} = state) do
    compactor = compactor_module(state)

    estimate = %{
      tokens: ExAthena.Compactor.estimate_tokens(state.messages, system_prompt(state)),
      max_tokens: compaction_window(state)
    }

    if function_exported?(compactor, :should_compact?, 2) and
         compactor.should_compact?(state, estimate) do
      _ = ExAthena.Hooks.run_lifecycle(state.hooks, :PreCompact, %{estimate: estimate})

      case compactor.compact(state, estimate) do
        {:compact, new_messages, metadata} ->
          new_budget = Map.get(metadata, :budget, state.budget)

          Events.emit(state.on_event, {:compaction, metadata})

          Telemetry.event(
            [:ex_athena, :compaction, :stop],
            %{
              before_tokens: Map.get(metadata, :before),
              after_tokens: Map.get(metadata, :after),
              dropped_count: Map.get(metadata, :dropped_count)
            },
            %{reason: Map.get(metadata, :reason)}
          )

          _ =
            ExAthena.Hooks.run_lifecycle(state.hooks, :PostCompact, %{
              metadata: metadata
            })

          {:ok, %{state | messages: new_messages, budget: new_budget}}

        :skip ->
          {:ok, state}

        {:error, _} = err ->
          err
      end
    else
      {:ok, state}
    end
  end

  defp compactor_module(%State{meta: meta}) do
    Map.get(meta, :compactor) ||
      Application.get_env(:ex_athena, :compactor_module) ||
      ExAthena.Compactor.Pipeline
  end

  # The system prompt is part of every request (it carries tool descriptions
  # and the skill catalog), so the compaction estimate must include it.
  # Extraction lives in ExAthena.Compactor.system_prompt/1, shared with
  # the pipeline stages' mid-run re-estimates.
  defp system_prompt(%State{} = state), do: ExAthena.Compactor.system_prompt(state)

  defp set_finish_reason(%State{} = state, reason) do
    put_in(state.meta[:finish_reason], reason)
  end

  # ── PreIteration hook ─────────────────────────────────────────────

  defp run_pre_iteration_hook(%State{} = state) do
    payload = %{
      iteration: state.iterations,
      unproductive_iterations: state.unproductive_iterations,
      fingerprint: state.last_tool_fingerprint || [],
      session_id: state.session_id
    }

    case ExAthena.Hooks.run_lifecycle_with_outputs(state.hooks, :PreIteration, payload) do
      %{halt: {:halt, reason}} -> {:halt, reason}
      %{injects: [_ | _] = msgs} -> {:ok, %{state | messages: state.messages ++ msgs}}
      _ -> {:ok, state}
    end
  end

  # ── No-progress tracking ──────────────────────────────────────────

  defp update_progress_tracking(prev_state, new_state) do
    current_fp = compute_tool_fingerprint(prev_state, new_state)
    productive? = check_productivity(prev_state, new_state, current_fp)

    if productive? do
      %{new_state | unproductive_iterations: 0, last_tool_fingerprint: current_fp}
    else
      %{
        new_state
        | unproductive_iterations: new_state.unproductive_iterations + 1,
          last_tool_fingerprint: current_fp
      }
    end
  end

  defp check_productivity(prev_state, new_state, current_fp) do
    if function_exported?(new_state.mode, :productivity_signal, 2) do
      new_state.mode.productivity_signal(prev_state, new_state)
    else
      default_productivity_signal(prev_state, new_state, current_fp)
    end
  end

  defp default_productivity_signal(prev_state, new_state, current_fp) do
    has_new_text? =
      new_state.messages
      |> Enum.drop(length(prev_state.messages))
      |> Enum.any?(fn
        %{role: :assistant, content: c} when is_binary(c) and byte_size(c) > 0 -> true
        _ -> false
      end)

    current_fp != prev_state.last_tool_fingerprint or has_new_text?
  end

  @doc false
  def compute_tool_fingerprint(prev_state, new_state) do
    new_msgs = Enum.drop(new_state.messages, length(prev_state.messages))

    calls =
      new_msgs
      |> Enum.flat_map(fn
        %{role: :assistant, tool_calls: calls} when is_list(calls) -> calls
        _ -> []
      end)
      |> Enum.map(fn tc ->
        args_bin =
          cond do
            is_nil(tc.arguments) -> "{}"
            is_binary(tc.arguments) -> tc.arguments
            true -> Jason.encode!(tc.arguments)
          end

        {tc.name, args_bin}
      end)
      |> Enum.sort()

    # Fold in a hash of the turn's tool RESULTS: a legitimately repeated
    # call whose OUTPUT changes (re-running tests after an edit, polling a
    # build) is progress, not a stall — name+args alone killed those runs.
    results_hash =
      new_msgs
      |> Enum.flat_map(fn
        %{role: :tool, tool_results: trs} when is_list(trs) -> Enum.map(trs, & &1.content)
        _ -> []
      end)
      |> :erlang.phash2()

    {calls, results_hash}
  end

  # ── Result construction ───────────────────────────────────────────

  defp to_result({:error, _} = err, _), do: err

  defp to_result(%State{} = state, started_at) do
    state = settle_spend(state)
    raw_finish_reason = state.meta[:finish_reason] || :stop

    # `finish` names the argument its payload came from; a `{:submitted, d}`
    # halt raised anywhere else carries no such claim, so it is left unsourced.
    {finish_reason, deliverable, deliverable_source, halted_reason} =
      case {raw_finish_reason, state.halted_reason} do
        {:error_halted, {:submitted, d, source}} -> {:submitted, d, source, nil}
        {:error_halted, {:submitted, d}} -> {:submitted, d, nil, nil}
        {reason, hr} -> {reason, nil, nil, hr}
      end

    final_text = extract_final_text(state)

    duration_ms = System.monotonic_time(:millisecond) - started_at

    result = %Result{
      text: final_text,
      messages: state.messages,
      finish_reason: finish_reason,
      halted_reason: halted_reason,
      error_diagnostic: state.meta[:error_diagnostic],
      deliverable: deliverable,
      deliverable_source: deliverable_source,
      iterations: state.iterations,
      tool_calls_made: state.tool_calls_made,
      usage: state.budget && state.budget.usage,
      cost_usd: state.budget && state.budget.cost_usd,
      duration_ms: duration_ms,
      model: state.request_template && state.request_template.model,
      provider: state.provider_mod,
      session_id: state.meta[:provider_session_id],
      conclusions: state.meta[:ledger] || [],
      todos: state.meta[:todos] || [],
      telemetry: %{},
      no_progress_snapshot: state.no_progress_snapshot
    }

    fire_terminal_hooks(state, result)

    if finish_reason == :submitted do
      Events.emit(state.on_event, {:submitted, deliverable})
    end

    Events.emit(state.on_event, {:done, result})

    {:ok, result}
  end

  # Stop (success) / StopFailure (error) fire before SessionEnd so any
  # cleanup hook attached to SessionEnd can read both. Halts in any of
  # these are recorded but don't override the already-set finish_reason
  # (we're past the loop body).
  defp fire_terminal_hooks(
         %State{hooks: hooks, session_id: sid, parent_session_id: psid},
         %Result{
           finish_reason: reason
         } = result
       ) do
    payload = %{
      session_id: sid,
      parent_session_id: psid,
      finish_reason: reason,
      result: result
    }

    # :budget_handback is a success (see Terminations): the run wrote its own
    # report on a tool-free final turn. A Stop hook must see it as one.
    if Terminations.success?(reason) do
      _ = ExAthena.Hooks.run_lifecycle(hooks, :Stop, payload)
    else
      _ = ExAthena.Hooks.run_lifecycle(hooks, :StopFailure, payload)
    end

    _ = ExAthena.Hooks.run_lifecycle(hooks, :SessionEnd, payload)
    :ok
  end

  defp extract_final_text(%State{messages: messages}) do
    # The last NON-BLANK assistant message's content is the final text.
    # Error terminations cut runs mid-flight on tool-call-only turns whose
    # text channel is whitespace after <think>-fence filtering — skipping
    # blanks hands callers the run's last real observation instead of "\n\n".
    # Errors with no non-blank assistant message leave text nil.
    messages
    |> Enum.reverse()
    |> Enum.find_value(nil, fn
      %{role: :assistant, content: c} when is_binary(c) ->
        if String.trim(c) == "", do: nil, else: c

      _ ->
        nil
    end)
  end

  # ── Initial state assembly ────────────────────────────────────────

  defp build_initial_state(prompt, opts) do
    # Capture the provider atom before pop_provider! converts it to a module,
    # so we can pass it (along with base_url / model / api_key) down to any
    # subagents this loop spawns via spawn_agent_opts in assigns.
    raw_provider =
      Keyword.get(opts, :provider) ||
        Application.get_env(:ex_athena, :default_provider)

    {provider_mod, opts} = Config.pop_provider!(opts)

    cwd = resolve_cwd(opts)
    phase = Keyword.get(opts, :phase, :default)
    allowed_roots = resolve_allowed_roots(opts, cwd)
    assigns = Keyword.get(opts, :assigns, %{})
    mode = opts |> Keyword.get(:mode, :react) |> Mode.resolve()
    session_id = Keyword.get(opts, :session_id) || generate_session_id()
    parent_session_id = Keyword.get(opts, :parent_session_id)

    max_budget_usd = Keyword.get(opts, :max_budget_usd)

    # 0 = uncapped, so a top-level run is unchanged unless configured.
    # Workers get their own default from SpawnAgent; see config/config.exs.
    max_input_tokens =
      Keyword.get(opts, :max_input_tokens, Tuning.get(:loop, :max_input_tokens, 0))

    tool_specs = opts |> Tools.resolve() |> normalize_tool_list()

    with :ok <- validate_tools(tool_specs),
         :ok <- validate_mode(mode) do
      # `function_exported?/3` does not load a module, so before the
      # provider's first call it answered false and the run lost the
      # model's real window and size.
      capabilities =
        if Code.ensure_loaded?(provider_mod) and
             function_exported?(provider_mod, :capabilities, 1) do
          provider_mod.capabilities(opts)
        else
          provider_mod.capabilities()
        end
        |> Map.merge(Keyword.get(opts, :capabilities, %{}))

      memory_messages = resolve_memory(cwd, opts)
      skills = resolve_skills(cwd, opts)

      conclusions? = Keyword.get(opts, :conclusions, true)

      request_template =
        prompt
        |> Request.new(opts)
        |> apply_skills_catalog(skills, tool_specs)
        |> apply_conclusion_contract(conclusions?)

      permissions_opts = %{
        phase: phase,
        allowed_tools: Keyword.get(opts, :allowed_tools),
        disallowed_tools: Keyword.get(opts, :disallowed_tools),
        # Tools the read-only :plan phase may run beyond the builtin
        # read-only set: specs that declared themselves read-only (module
        # `read_only?/0` / MCP readOnlyHint) plus any names the host passed
        # explicitly via `readonly_tools:`.
        readonly_tools:
          Keyword.get(opts, :readonly_tools, []) ++
            for(spec <- tool_specs, spec.read_only?, do: spec.name),
        can_use_tool: Keyword.get(opts, :can_use_tool)
      }

      hooks_table = Keyword.get(opts, :hooks, %{})

      # Tools that fire hooks (e.g. SpawnAgent for SubagentStart/Stop) read
      # them from ctx.assigns[:hooks]. Carrying them through the context
      # avoids tools needing direct access to Loop.State.
      #
      # spawn_agent_opts carries the parent's connection config so subagents
      # inherit provider / base_url / model without needing explicit opts.
      # Map.put_new keeps a grandparent's config when this loop is itself a
      # subagent and the parent already set spawn_agent_opts.
      inherited_provider_opts =
        raw_provider
        |> inherit_provider_opts(opts)
        |> inherit_tool_ui_forwarder(opts)

      # When a Coordinator observes this run, tee every host event to it
      # (attributed as :main) and wire the side channels subagents use for
      # per-agent attribution. The coordinator is observational only — all
      # traffic is cast, so its absence or death never affects the run.
      coordinator = Keyword.get(opts, :coordinator)
      on_event = opts |> Keyword.get(:on_event) |> tee_coordinator(coordinator)

      assigns =
        assigns
        |> Map.put_new(:hooks, hooks_table)
        |> Map.put_new(
          :tool_timeout_ms,
          budget_opt(opts, :tool_timeout_ms, @default_tool_timeout_ms)
        )
        |> Map.put_new(:spawn_agent_opts, inherited_provider_opts)
        # This run's discovered skills, so `ExAthena.Tools.Skill` can check a
        # name against the same catalog the system prompt lists. Map.put, not
        # put_new: a subagent inherits the parent's assigns, and it resolves
        # its own skills from its own cwd — the inherited copy is the wrong
        # catalog.
        |> Map.put(:skills, skills)
        # THIS run's effective permission guardrails, read by SpawnAgent so a
        # child is never more privileged than its parent (issue #130): the
        # deny/allow lists and approval callback are clamped onto every
        # sub_opts. Map.put (not put_new) — when this loop is itself a
        # subagent, assigns arrive pre-populated with the PARENT's guardrails,
        # and grandchildren must clamp against THIS run's (already-clamped)
        # settings, not the stale copy.
        |> Map.put(:run_permissions, permissions_opts)
        # web_fetch SSRF opt-out: local/private hosts are refused by default
        # (regardless of confinement); hosts opt in per run. put_new keeps a
        # value the caller already placed in assigns.
        |> Map.put_new(:allow_local_hosts, Keyword.get(opts, :allow_local_hosts, false))
        # Tools that surface events to the host (SpawnAgent's
        # subagent_spawn/result boundary events) read the callback from the
        # tool context. put_new keeps a callback the caller (or a spawning
        # parent) already placed in assigns.
        |> maybe_put_new_on_event(on_event)
        # One worker allowance for the whole tree: seeded here for a top-level
        # run, and left alone for a subagent, whose assigns already carry the
        # run's counter (put_new). Seeding it in SpawnAgent instead would give
        # every branch its own allowance and cap nothing.
        |> ExAthena.Agents.Quota.install()
        |> ExAthena.Agents.RunFolder.install()
        |> Spend.install(max_budget_usd, max_input_tokens)
        |> wire_coordinator(coordinator)
        |> maybe_put_subagent_suffix(Keyword.get(opts, :subagent_prompt_suffix))
        |> put_helper_rails()

      if coordinator, do: ExAthena.Orchestrator.Coordinator.attach_run(coordinator, self())

      ctx =
        ExAthena.ToolContext.new(
          cwd: cwd,
          phase: phase,
          session_id: session_id,
          allowed_roots: allowed_roots,
          confine_mode: resolve_confine_mode(opts),
          assigns: assigns
        )

      preloaded_skills =
        []
        |> Skills.preload(skills, Keyword.get(opts, :preload_skills, []))

      initial_messages =
        memory_messages ++ preloaded_skills ++ request_template.messages

      # UserPromptSubmit fires before the first iteration. Hooks can
      # `{:inject, msg}` to add context, `{:transform, new_prompt}` to
      # rewrite the user message, or `{:halt, reason}` to abort. Only
      # the most-recently-added user message (the prompt the caller
      # passed) is replaced when transformed.
      {initial_messages, request_message, ups_halt} =
        apply_user_prompt_submit(hooks_table, initial_messages, %{
          prompt: prompt,
          session_id: session_id,
          parent_session_id: parent_session_id
        })

      state = %State{
        messages: initial_messages,
        tool_specs: tool_specs,
        capabilities: capabilities,
        provider_mod: provider_mod,
        provider_opts: Config.provider_opts(provider_mod, opts, raw_provider),
        request_template: request_template,
        permissions_opts: permissions_opts,
        hooks: Keyword.get(opts, :hooks, %{}) |> ImplicitDiagnostics.maybe_merge(),
        ctx: ctx,
        on_event: on_event,
        budget: Budget.new(),
        # Resolution order is per-call > config > built-in default, matching
        # ExAthena.Config. These had no config layer at all, so the web UI —
        # which passes none of them — could never change the run budget that
        # trips :error_max_turns.
        max_iterations: budget_opt(opts, :max_iterations, @default_max_iterations),
        max_consecutive_mistakes:
          budget_opt(opts, :max_consecutive_mistakes, @default_max_mistakes),
        max_unproductive_iterations:
          budget_opt(
            opts,
            :max_unproductive_iterations,
            @default_max_unproductive_iterations
          ),
        max_budget_usd: max_budget_usd,
        max_input_tokens: max_input_tokens,
        tool_timeout_ms: budget_opt(opts, :tool_timeout_ms, @default_tool_timeout_ms),
        max_concurrency: budget_opt(opts, :max_concurrency, @default_max_concurrency),
        mode: mode,
        mode_state: %{},
        session_id: session_id,
        parent_session_id: parent_session_id,
        meta:
          opts
          |> compaction_meta()
          |> Map.put(:skills, skills)
          |> Map.put(:memory_count, length(memory_messages))
          |> Map.put(:preloaded_skill_count, length(preloaded_skills))
          # Provider atom + queue opts for the per-call RequestQueue gate.
          # Modes wrap each provider call in RequestQueue.with_slot/3 so
          # concurrent loops (subagents!) serialize on scarce local GPU
          # slots. queue_timeout defaults to :infinity inside the loop —
          # the run's own timeout/budget guards bound total time, and a
          # queued subagent legitimately waits minutes for a slot.
          |> Map.put(:provider_atom, raw_provider)
          |> Map.put(:queue_opts,
            queue: Keyword.get(opts, :queue, true),
            timeout: Keyword.get(opts, :queue_timeout, :infinity)
          )
          # Per-iteration conclusions (see ExAthena.Conclusions): modes emit
          # {:conclusion, …} events and keep a rolling ledger here that is
          # recited back to the model at the request tail each turn.
          |> Map.put(:conclusions, conclusions?)
          # Opt-in micro-LLM distillation of thinking-blob conclusions
          # (see ReAct.maybe_summarize_conclusion).
          |> Map.put(:conclusion_summarizer, Keyword.get(opts, :conclusion_summarizer, false))
          |> Map.put(:ledger, [])
          |> maybe_put_halt(ups_halt)
          # The message this run answers, so the chat's finish checks scope to
          # it and never to a message a hook added (see Loop.FinishChecks).
          |> Map.put(:request_message, request_message)
          |> Map.put(:inbox, inbox_opt(opts, parent_session_id))
      }

      _ =
        ExAthena.Hooks.run_lifecycle(state.hooks, :SessionStart, %{
          session_id: session_id,
          parent_session_id: parent_session_id
        })

      {:ok, state}
    end
  end

  defp maybe_put_new_on_event(assigns, nil), do: assigns
  defp maybe_put_new_on_event(assigns, on_event), do: Map.put_new(assigns, :on_event, on_event)

  # ── Coordinator wiring (see ExAthena.Orchestrator.Coordinator) ─────

  defp tee_coordinator(on_event, nil), do: on_event

  defp tee_coordinator(on_event, coordinator) do
    fn event ->
      ExAthena.Orchestrator.Coordinator.notify(coordinator, :main, event)
      if is_function(on_event, 1), do: on_event.(event)
      :ok
    end
  end

  defp wire_coordinator(assigns, nil), do: assigns

  defp wire_coordinator(assigns, coordinator) do
    existing_todo_writer = assigns[:todo_writer]

    todo_writer = fn todos ->
      ExAthena.Orchestrator.Coordinator.notify(coordinator, :main, {:todos, todos})
      if is_function(existing_todo_writer, 1), do: existing_todo_writer.(todos)
      :ok
    end

    # SpawnAgent tags each subagent's events with its generated id through
    # this sink so the coordinator can attribute them per agent.
    sink = fn sub_id, event ->
      ExAthena.Orchestrator.Coordinator.notify(coordinator, sub_id, event)
    end

    # The read side of the same channel. A worker killed on timeout takes its
    # Result with it, so the coordinator's observation is the only surviving
    # record of what it had found — SpawnAgent reads it back to build the
    # handoff digest instead of returning a bare timeout.
    progress_reader = fn sub_id ->
      ExAthena.Orchestrator.Coordinator.agent_info(coordinator, sub_id)
    end

    assigns
    |> Map.put(:todo_writer, todo_writer)
    |> Map.put(:agent_event_sink, sink)
    |> Map.put(:agent_progress_reader, progress_reader)
  end

  # Every top-level chat briefs its helpers the way Orchestrate did (issue
  # 320): a full four-part brief, its missing parts filled with defaults
  # (`SpawnAgent`'s strict spawn), and the worker contract in each helper's
  # prompt. put_new, so a caller's own setting wins. A helper's assigns already
  # carry the parent's choice, and SpawnAgent clears neither.
  defp put_helper_rails(assigns) do
    if Map.get(assigns, :agent_depth, 0) == 0 do
      assigns
      |> Map.put_new(:strict_spawn, true)
      |> Map.put_new(:subagent_prompt_suffix, ExAthena.Agents.WorkerContract.text())
    else
      assigns
    end
  end

  # Helpers get no inbox: a message is for the chat the person talks to.
  defp inbox_opt(opts, nil) do
    case Keyword.get(opts, :inbox) do
      fun when is_function(fun, 0) -> fun
      _ -> nil
    end
  end

  defp inbox_opt(_opts, _parent), do: nil

  defp validate_mode({:error, _} = removed), do: removed
  defp validate_mode(_mode), do: :ok

  defp maybe_put_subagent_suffix(assigns, nil), do: assigns

  defp maybe_put_subagent_suffix(assigns, suffix) when is_binary(suffix),
    do: Map.put_new(assigns, :subagent_prompt_suffix, suffix)

  # The CONCLUSION prompt contract (see ExAthena.Conclusions). Lenient by
  # design — the extraction has tail/derived fallbacks, so a model that
  # forgets the marker still produces a usable conclusion.
  @conclusion_contract """
  ## Conclusion protocol
  End EVERY reply — including replies that call tools — with a final line
  of exactly this form, as VISIBLE text OUTSIDE your thinking (after the
  </think> block, never inside it):
  CONCLUSION: <one sentence stating what you LEARNED or decided this turn>
  State findings ("X uses YAML frontmatter", "no blog directory exists"),
  not intentions ("let me check X").
  """

  defp apply_conclusion_contract(request, false), do: request

  defp apply_conclusion_contract(request, true) do
    contract = String.trim(@conclusion_contract)

    system_prompt =
      case request.system_prompt do
        nil -> contract
        "" -> contract
        existing -> existing <> "\n\n" <> contract
      end

    %{request | system_prompt: system_prompt}
  end

  defp apply_user_prompt_submit(hooks, messages, payload) do
    outputs = ExAthena.Hooks.run_lifecycle_with_outputs(hooks, :UserPromptSubmit, payload)

    sent = apply_transform(messages, outputs.transform)

    {sent ++ outputs.injects, ExAthena.Loop.FinishChecks.request_message(sent), outputs.halt}
  end

  # Replace the last user-role message's content with the transformed prompt.
  # If there's no user message in the list (system-prompt-only opening), we
  # append the transformed prompt as a user message.
  defp apply_transform(messages, nil), do: messages

  defp apply_transform(messages, prompt) when is_binary(prompt) do
    case last_user_index(messages) do
      nil ->
        messages ++ [ExAthena.Messages.user(prompt)]

      idx ->
        List.update_at(messages, idx, fn msg -> %{msg | content: prompt} end)
    end
  end

  defp last_user_index(messages) do
    messages
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn
      {%{role: :user}, idx} -> idx
      _ -> nil
    end)
  end

  defp maybe_put_halt(meta, nil), do: meta
  defp maybe_put_halt(meta, {:halt, reason}), do: Map.put(meta, :early_halt, reason)

  defp generate_session_id do
    16
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  # A cwd such as `link/..` names one folder as text and another to the system.
  # In a confined run the tools, the shell and the roots must all mean the
  # system's one, so it is resolved once here.
  defp resolve_cwd(opts) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    confined? = opts[:allowed_roots] || opts[:confine]

    if confined? && ".." in Path.split(cwd),
      do: ExAthena.ToolContext.real_path(cwd),
      else: cwd
  end

  # Confinement roots for this run (nil = unconfined, the default). `:allowed_roots`
  # takes an explicit list (cwd is always added); `confine: true` is shorthand for
  # `[cwd]`, and `confine: :best_effort` additionally degrades bash's missing-
  # sandbox-helper behaviour from fail-closed to warn-and-run (see
  # `resolve_confine_mode/1`). Roots are expanded to absolute, deduped, and
  # cwd-anchored so every confined run can at least reach its own working
  # directory.
  defp resolve_allowed_roots(opts, cwd) do
    cond do
      roots = Keyword.get(opts, :allowed_roots) ->
        [cwd | List.wrap(roots)]
        |> Enum.map(&Path.expand/1)
        |> Enum.uniq()

      Keyword.get(opts, :confine, false) ->
        [Path.expand(cwd)]

      true ->
        nil
    end
  end

  # What bash does when the run is confined but no OS sandbox helper exists:
  # `:enforced` (default — every `confine:`/`allowed_roots:` form) refuses to
  # run the command (fail-closed, issue #135); only the explicit
  # `confine: :best_effort` opt-in degrades to warn-and-run-unconfined.
  defp resolve_confine_mode(opts) do
    case Keyword.get(opts, :confine) do
      :best_effort -> :best_effort
      _ -> :enforced
    end
  end

  # Build the keyword list stored in assigns[:spawn_agent_opts] so subagents
  # launched by spawn_agent inherit the parent's connection settings.
  defp inherit_provider_opts(provider, opts) do
    [provider: provider]
    |> put_inherited(:base_url, opts)
    |> put_inherited(:model, opts)
    |> put_inherited(:api_key, opts)
    |> put_inherited(:permission_mode, opts)
    |> put_inherited(:conclusion_summarizer, opts)
  end

  # Forward :tool_ui events from subagents up to the parent's on_event so the
  # diff panel sees edits made inside spawn_agent. All other event kinds are
  # filtered out to avoid polluting the parent's chat stream with subagent
  # content/tool_call/tool_result events.
  defp inherit_tool_ui_forwarder(acc, opts) do
    case Keyword.fetch(opts, :on_event) do
      {:ok, parent_on_event} when is_function(parent_on_event, 1) ->
        forwarder = fn
          {:tool_ui, _} = event -> parent_on_event.(event)
          _ -> :ok
        end

        Keyword.put(acc, :on_event, forwarder)

      _ ->
        acc
    end
  end

  defp put_inherited(acc, key, opts) do
    case Keyword.fetch(opts, key) do
      {:ok, val} -> Keyword.put(acc, key, val)
      :error -> acc
    end
  end

  # ── Memory + skills resolution ────────────────────────────────────

  # Per-call opt, else the `:loop` config namespace, else the built-in.
  defp budget_opt(opts, key, default) do
    Keyword.get(opts, key, Tuning.get(:loop, key, default))
  end

  defp resolve_memory(_cwd, opts) do
    case Keyword.get(opts, :memory, :auto) do
      false -> []
      :auto -> Memory.discover(opts |> Keyword.get(:cwd) || File.cwd!())
      list when is_list(list) -> list
    end
  end

  defp resolve_skills(_cwd, opts) do
    case Keyword.get(opts, :skills, :auto) do
      false -> %{}
      :auto -> Skills.discover(opts |> Keyword.get(:cwd) || File.cwd!())
      map when is_map(map) -> map
    end
  end

  defp apply_skills_catalog(%Request{} = request, skills, _tool_specs)
       when map_size(skills) == 0,
       do: request

  defp apply_skills_catalog(%Request{system_prompt: sp} = request, skills, tool_specs) do
    # The catalog teaches the entry point this run actually has: the tool
    # when it was granted, the sentinel when it was not (issue 247).
    skill_tool? = Enum.any?(tool_specs, &(&1.name == SkillTool.name()))
    catalog = Skills.catalog_section(skills, skill_tool: skill_tool?)

    new_sp =
      case {sp, catalog} do
        {_, ""} -> sp
        {nil, c} -> c
        {prefix, c} -> prefix <> "\n\n" <> c
      end

    %{request | system_prompt: new_sp}
  end

  defp normalize_tool_list(specs) when is_list(specs), do: specs

  defp validate_tools(tool_modules) do
    try do
      Tools.validate!(tool_modules)
      :ok
    rescue
      e in ArgumentError ->
        {:error, Error.new(:bad_request, Exception.message(e), provider: :loop)}
    end
  end

  defp compaction_meta(opts) do
    [
      :compactor,
      :compact_at,
      :pinned_prefix_count,
      :live_suffix_count,
      :conversation_id,
      :agent_id,
      :reactive_compact,
      :auto_pin
    ]
    |> Enum.reduce(%{}, fn key, acc ->
      case Keyword.get(opts, key) do
        nil -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end
end
