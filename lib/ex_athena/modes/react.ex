defmodule ExAthena.Modes.ReAct do
  @moduledoc """
  Default mode: Reason-Act cycle.

  Each iteration:

    1. Build a Request from current messages + tools + system prompt.
    2. Call the provider — uses `stream/3` when the loop was started with
       `on_event:` set, translating provider `%Streaming.Event{}` deltas
       into Loop tuples (`{:content, chunk}`, `{:thinking, chunk}`) so
       they reach the caller in real time; falls back to one-shot
       `query/2` when no event callback is registered. When deltas
       streamed, the end-of-turn full-text emission is suppressed.
    3. Extract tool calls (native, or TextTagged fallback via
       `ExAthena.ToolCalls`).
    4. If no tool calls: emit `{:content, text}`, set `finish_reason:
       :stop`, and halt.
    5. If tool calls: run them (parallel-safe ones concurrently, mutating
       ones serially), append results, continue.

  Budget + mistake-counter checks happen between iterations in the kernel.
  This mode only implements the turn-by-turn behaviour.
  """

  @behaviour ExAthena.Loop.Mode

  alias ExAthena.{Messages, Permissions, Skills, Telemetry, Tuning}

  alias ExAthena.Loop.{
    BudgetPressure,
    Events,
    FinishChecks,
    Inference,
    NarratedStop,
    Parallel,
    State
  }

  alias ExAthena.Messages.ToolCall
  alias ExAthena.Tools
  alias ExAthena.Tools.Skill, as: SkillTool

  @impl true
  def init(%State{} = state), do: {:ok, small_model_rules(state)}

  # Issue 321. A small local model picks the right tool about 3 times in 4,
  # and sending a helper well is a harder call than picking a tool. So in the
  # top-level chat, below `chat.small_model_below_b` billion parameters, the
  # helper tools start off and the model is told to keep a to-do list.
  # `chat.helpers` overrides the first half: `:on` keeps helpers for every
  # model, `:off` removes them for every model. A model of unknown size counts
  # as large. The note goes in the system prompt once, so the prompt prefix
  # stays the same turn to turn and a local server's prompt cache holds.
  @helper_tools ~w(spawn_agent read_worker_report)

  # From bench/small_models.exs (docs/design/306-small-models.md, measured
  # 2026-11-27): helpers were sent in every run at 9.7B and 14.8B, in 1 of 3 at
  # 4B and never at 3.2B.
  @small_model_below_b 8

  @todo_note """
  ## Keep a to-do list
  When a task takes more than one step, call todo_write before you start, with
  one item per step. Mark an item in_progress when you start it and completed
  when it is done, and always send the whole list. A question you can answer
  in one step needs no list.\
  """

  defp small_model_rules(%State{} = state) do
    if top_chat?(state) do
      small? = small_model?(state)

      state
      |> drop_helpers(helpers_on?(small?))
      |> add_todo_note(small?)
      |> add_plan_note()
    else
      state
    end
  end

  defp small_model?(%State{capabilities: caps}) do
    case Map.get(caps || %{}, :params_b) do
      size when is_number(size) ->
        size < Tuning.get(:chat, :small_model_below_b, @small_model_below_b)

      _ ->
        false
    end
  end

  defp helpers_on?(small?) do
    case Tuning.get(:chat, :helpers, :auto) do
      :on -> true
      :off -> false
      _auto -> not small?
    end
  end

  defp drop_helpers(state, true), do: state

  defp drop_helpers(state, false) do
    %{
      state
      | tool_specs: Enum.reject(state.tool_specs, &(&1.name in @helper_tools)),
        meta: Map.put(state.meta, :helpers_off?, true)
    }
  end

  defp add_todo_note(state, false), do: state
  defp add_todo_note(state, true), do: append_system(state, @todo_note)

  # Issue 322. A chat pinned read-only is the plan step: it looks around, then
  # shows a plan the person approves before anything changes. Only when the
  # chat holds `plan_mode`, which carries the plan to the approval.
  @plan_note """
  ## Read only
  This chat is read only: look around with the read-only tools and change
  nothing. When you have a plan, call plan_mode with action "exit" and the plan
  in `plan`, one step per line. The person approves it before anything
  changes; if they ask you to keep planning, refine it and ask again.\
  """

  defp add_plan_note(%State{ctx: %{phase: :plan}} = state) do
    if Tools.find(state.tool_specs, "plan_mode"),
      do: append_system(state, @plan_note),
      else: state
  end

  defp add_plan_note(state), do: state

  defp append_system(%State{request_template: template} = state, note) do
    prompt =
      case template.system_prompt do
        p when p in [nil, ""] -> note
        p -> p <> "\n\n" <> note
      end

    %{state | request_template: %{template | system_prompt: prompt}}
  end

  @impl true
  def productivity_signal(prev_state, new_state) do
    current_fp = ExAthena.Loop.compute_tool_fingerprint(prev_state, new_state)

    # Text only counts as progress when it is non-blank AND differs from the
    # previous assistant turn — local reasoning models often emit a bare " "
    # or repeat the same sentence while re-issuing identical tool calls,
    # which must not reset the no-progress guard.
    prev_text = last_assistant_text(prev_state.messages)

    has_new_text? =
      new_state.messages
      |> Enum.drop(length(prev_state.messages))
      |> Enum.any?(fn
        %{role: :assistant, content: c} when is_binary(c) ->
          trimmed = String.trim(c)
          trimmed != "" and trimmed != prev_text

        _ ->
          false
      end)

    current_fp != prev_state.last_tool_fingerprint or has_new_text?
  end

  defp last_assistant_text(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{role: :assistant, content: c} when is_binary(c) -> String.trim(c)
      _ -> nil
    end)
  end

  @impl true
  def iterate(%State{} = state) do
    # Issue 237. Past `loop.handback_at_percent` of its wall-clock budget a
    # worker gets ONE more turn, and that turn is for the report: no tools, and
    # whatever text comes back is its own account of itself. Decided here, at
    # the top of the turn, so the transient-error retry inside `do_iterate/3`
    # re-sends the same shape of request.
    handback? = BudgetPressure.handback?(state, System.monotonic_time(:millisecond))
    {request, steers} = build_request(state, handback?)
    state = mark_research_noted(state, handback?)

    # ChatParams hooks fire just before the provider call so callers can
    # adjust temperature / tools / system_prompt per turn without
    # subclassing the mode. `{:inject, msg}` returns appended to the
    # request's messages; `{:halt, _}` short-circuits. Fired here — once
    # per iteration, outside `do_iterate` — so the transient-error retry
    # cannot double-fire hooks or double-append injected messages.
    case Inference.apply_chat_params(state, request) do
      {:halt, reason} ->
        state =
          %{state | halted_reason: reason}
          |> set_finish_reason(:error_halted)

        {:halt, state}

      {:ok, request, state} ->
        # Recorded only once the request is going out: a hook that halts here
        # means the model never got these notes.
        emit_steers(state, steers)
        state |> do_iterate(request, handback?) |> check_finish()
    end
  end

  # The one chat checks its work before it says done (issue 320): see
  # `ExAthena.Loop.FinishChecks`. Only when ReAct IS the run's mode — a custom
  # mode that wraps it decides its own halts — and only at the top: a helper's report carries what it ran, and the chat
  # reads that.
  defp check_finish({:halt, %State{} = halted} = halt) do
    if top_chat?(halted) do
      with :pass <- finish_checks(halted),
           :pass <- open_steps(halted) do
        halt
      end
    else
      halt
    end
  end

  defp check_finish(other), do: other

  defp top_chat?(%State{mode: mode} = state) do
    mode == __MODULE__ and not worker?(state) and
      Map.get(state.ctx.assigns || %{}, :agent_depth, 0) == 0
  end

  defp finish_checks(halted) do
    if Tuning.get(:chat, :finish_checks, true) == true,
      do: FinishChecks.run(halted),
      else: :pass
  end

  # A chat that stops with steps still open on its own to-do list usually
  # narrated the next step instead of taking it (issue 321; the pending-todo nudge
  # Orchestrate had). Once per request, so the second stop is
  # final. A chat with no list is answering a question and is left alone, and
  # in the read-only phase an open list IS the plan it stops to show.
  @open_steps_marker "[chat runtime: open steps]"

  defp open_steps(%State{} = halted) do
    pending = pending_todos(halted)

    cond do
      pending == [] or halted.ctx.phase == :plan ->
        :pass

      not (halted.meta[:finish_reason] == :stop or FinishChecks.submitted?(halted)) ->
        :pass

      open_steps_nudged?(halted) or not FinishChecks.turn_left?(halted) ->
        :pass

      true ->
        note =
          @open_steps_marker <>
            " You stopped with steps still open on your to-do list: " <>
            Enum.map_join(pending, "; ", &todo_content/1) <>
            ". Do the next one now. If the task is truly done, or a step cannot be " <>
            "done, mark the list to match and say so in your answer."

        Events.emit(halted.on_event, {:steer, %{kind: :open_steps, text: note}})

        {:continue,
         halted
         |> FinishChecks.redirect(note)
         |> Map.put(:halted_reason, nil)
         |> Map.update!(:mode_state, &Map.put(&1 || %{}, :open_steps_nudged, true))
         |> Map.put(:meta, Map.delete(halted.meta, :finish_reason))}
    end
  end

  defp open_steps_nudged?(halted) do
    (halted.mode_state || %{})[:open_steps_nudged] == true or
      halted
      |> FinishChecks.current_task()
      |> FinishChecks.runtime_notes()
      |> Enum.any?(&String.starts_with?(&1, @open_steps_marker))
  end

  defp pending_todos(state) do
    Enum.filter(state.meta[:todos] || [], fn todo ->
      todo_field(todo, :status) in [nil, "pending", "in_progress"]
    end)
  end

  defp todo_content(todo), do: to_string(todo_field(todo, :content))

  defp todo_field(todo, key) when is_map(todo),
    do: Map.get(todo, key) || Map.get(todo, to_string(key))

  defp todo_field(_todo, _key), do: nil

  defp do_iterate(%State{} = state, request, handback?) do
    {stream_cb, counters} = stream_callback(state)

    # The main turn is a full, turn-shaped call: a starved response
    # (issue #194 — the model burned the whole completion budget on
    # reasoning, producing no text and no tool calls) surfaces the kernel's
    # typed capacity signal so it retries this iteration once with an
    # escalated max_tokens instead of mis-reporting success. The
    # usage-folded state rides along so the starved attempt's token burn
    # stays on the budget.
    case Inference.call(state, request,
           purpose: :turn,
           starvation: :surface,
           chat_params: false,
           stream_cb: stream_cb
         ) do
      {:ok, response, state} ->
        # A successful call re-arms the transient-error retry budget.
        state = put_in(state.meta[:retried_transient?], false)

        # Providers with server-side conversation state (e.g. the Claude Code
        # CLI) report a session id; keep the latest so the Result can surface
        # it for hosts to pass back as `resume:`.
        state = stash_session_id(state, response)

        handle_turn(state, request, response, counters, handback?)

      {:error, {:error_thinking_starved, _info, %State{}}} = starved ->
        starved

      {:error, %ExAthena.Error{kind: :unauthorized} = reason} ->
        state =
          %{state | halted_reason: reason}
          |> set_finish_reason(:error_provider_auth)

        {:halt, state}

      # The prompt exceeded the model's context window (req_llm maps an HTTP
      # 413 to `:context_length_exceeded`). Surface the kernel's typed
      # capacity signal so it force-compacts the existing context and retries
      # this iteration once, rather than dying as a generic execution error.
      {:error, %ExAthena.Error{kind: :context_length_exceeded}} ->
        {:error, :error_prompt_too_long}

      {:error, reason} ->
        # One bounded retry for TRANSIENT provider failures — a single exo
        # hiccup / transport blip used to kill whole runs (Req doesn't
        # retry POSTs). Anything else, or a second failure, halts.
        # `!= true` (not `not …`) because :retried_transient? is unset (nil) on
        # the first transient error — `not nil` raises ArgumentError.
        if transient_error?(reason) and state.meta[:retried_transient?] != true do
          state = put_in(state.meta[:retried_transient?], true)
          # Honors the server's Retry-After hint (capped) when the error
          # carries one; falls back to a 2s default. See Error.retry_delay_ms/2.
          Process.sleep(ExAthena.Error.retry_delay_ms(reason))
          do_iterate(state, request, handback?)
        else
          state =
            %{state | halted_reason: reason}
            |> set_finish_reason(:error_during_execution)

          {:halt, state}
        end
    end
  end

  # Everything after a healthy (non-starved) provider response: emit the
  # end-of-turn text/thinking, extract tool calls, and either terminate on a
  # tool-free answer or execute the batch and continue.
  # The handback turn (issue 237). It carried no tools, so there is nothing to
  # run and no next turn to run it in: the text IS the report. Any tool calls
  # the model emitted anyway are dropped rather than executed — running them
  # would spend the very budget this turn exists to protect, and the parent
  # would still get nothing. `:budget_handback` is a success termination, so
  # `SpawnAgent` hands the parent these words instead of a rebuilt digest.
  defp handle_turn(%State{} = state, _request, response, counters, true) do
    streamed_text? = counters != nil and :counters.get(counters, 1) > 0
    streamed_thinking? = counters != nil and :counters.get(counters, 2) > 0

    unless streamed_thinking?, do: maybe_emit_thinking(state.on_event, response)
    unless streamed_text?, do: maybe_emit_content(state.on_event, response)

    state = record_conclusion(state, response, [])

    state =
      %{state | messages: state.messages ++ [Messages.assistant(response.text)]}
      |> set_finish_reason(:budget_handback)

    {:halt, state}
  end

  defp handle_turn(%State{} = state, request, response, counters, false) do
    # When deltas already streamed to the host this turn, suppress the
    # end-of-turn full-text/full-thinking emission to avoid duplicates.
    # Counter-based (not static) because providers may export stream/3
    # yet emit zero deltas — those still need the final emission.
    streamed_text? = counters != nil and :counters.get(counters, 1) > 0
    streamed_thinking? = counters != nil and :counters.get(counters, 2) > 0

    case ExAthena.ToolCalls.extract(
           %{tool_calls: response.tool_calls, text: response.text},
           state.capabilities
         ) do
      {:ok, []} ->
        # Terminal: model returned plain text with no tool calls — unless that
        # text is a worker narrating a next action it never took (issue 258).
        unless streamed_thinking?, do: maybe_emit_thinking(state.on_event, response)
        unless streamed_text?, do: maybe_emit_content(state.on_event, response)

        state = record_conclusion(state, response, [])

        state = %{state | messages: state.messages ++ [Messages.assistant(response.text)]}

        case maybe_nudge_narration(state, response.text) do
          {:continue, state} -> {:continue, state}
          :terminal -> {:halt, set_finish_reason(state, :stop)}
        end

      {:ok, tool_calls} ->
        unless streamed_thinking?, do: maybe_emit_thinking(state.on_event, response)
        unless streamed_text?, do: maybe_emit_content(state.on_event, response)

        state = record_conclusion(state, response, tool_calls)

        # Reasoning rides on the message (verbatim) so providers can
        # replay it within the current tool loop — dropping it between
        # tool calls measurably degrades multi-step tool use on
        # reasoning models (MiniMax ablation: −36% τ²-bench).
        assistant_msg = Messages.assistant(response.text, tool_calls, response.thinking)
        state = %{state | messages: state.messages ++ [assistant_msg]}

        runner = fn call, st -> run_single_tool_call(call, st) end
        mistakes_before = state.consecutive_mistakes

        case Parallel.run(tool_calls, state, runner) do
          {:ok, tool_messages, state} ->
            # Mistakes count at most ONCE per turn — a single turn with
            # 3 hallucinated calls used to terminate the run before the
            # model ever saw the redirect errors (turn-boundary
            # counting; the guard measures consecutive BAD TURNS).
            state = %{
              state
              | consecutive_mistakes: min(state.consecutive_mistakes, mistakes_before + 1),
                messages: state.messages ++ tool_messages,
                tool_calls_made: state.tool_calls_made + length(tool_calls)
            }

            # Track the run's latest successful todo list (like the
            # conclusions ledger) — exposed on Result.todos so failed
            # workers can hand back Completed/Remaining.
            state = record_todos(state, tool_calls, tool_messages)

            # Turn-boundary reset on any success — see ADR adr-1-reset-consecutive-mistakes-at-turn-boundary.md.
            state =
              if any_tool_success?(tool_messages),
                do: reset_mistakes(state),
                else: state

            state = maybe_attach_skills(state, response.text, tool_calls, tool_messages)

            {:continue, state}

          {:halt, reason, state} ->
            state =
              %{state | halted_reason: reason}
              |> set_finish_reason(:error_halted)

            {:halt, state}
        end

      {:error, reason} ->
        diagnostic = %{
          schema: request.response_format,
          received: response.text,
          violations: [%{reason: inspect(reason)}]
        }

        state = %{state | halted_reason: {:tool_call_parse_failed, reason}}
        state = put_in(state.meta[:error_diagnostic], diagnostic)
        state = set_finish_reason(state, :error_schema_validation)

        {:halt, state}
    end
  end

  defp transient_error?(%ExAthena.Error{kind: kind}),
    do: kind in [:server_error, :timeout, :transport, :rate_limited]

  defp transient_error?(:timeout), do: true
  defp transient_error?(_), do: false

  # ── Tool execution for one call ───────────────────────────────────

  defp run_single_tool_call(%ToolCall{} = call, state) do
    # Surface the call to the host BEFORE gating/execution so UIs can show a
    # "running…" state — matching the Claude Code provider, whose tool-call
    # events stream when the model requests the tool. The matching
    # {:tool_result, _} follows once the call is gated/executed.
    Events.emit(state.on_event, {:tool_call, call})

    case Parallel.pre_tool_gate(call, state) do
      :allow ->
        do_execute(call, state)

      {:deny, %Permissions.Denial{reason: reason_str}} ->
        result = Messages.tool_result(call.id, reason_str, true)
        state = bump_mistake(state)
        Parallel.emit_result_events(state, call, result)
        {result, state}

      {:deny, reason} ->
        result = Messages.tool_result(call.id, "permission denied: #{inspect(reason)}", true)
        state = bump_mistake(state)
        Parallel.emit_result_events(state, call, result)
        {result, state}

      {:halt, reason} ->
        {{:halt, reason}, state}
    end
  end

  # Parse-failure sentinel (Native.parse) — per-call repair error so the
  # model fixes its JSON instead of the batch (or run) dying.
  defp do_execute(%ToolCall{arguments: %{"__invalid_json__" => raw}} = call, state) do
    result =
      Messages.tool_result(
        call.id,
        "tool arguments were not valid JSON: #{raw}. " <>
          "Re-send the #{call.name} call with corrected JSON arguments.",
        true
      )

    state = bump_mistake(state)
    Parallel.emit_result_events(state, call, result)
    {result, state}
  end

  # Malformed call (issue 246): the parser scoped a fence badly and the
  # whole fragment — newline, markup and all — became the "name". This is
  # not a wrong tool choice, so `unknown_tool_error/2` (built for that case)
  # is the wrong answer: there is no toolset to consult, and the near-match
  # suggestion has nothing plausible to compare against. Checked before
  # `Tools.find/2` so a malformed name is never mistaken for a lookup miss.
  #
  # Uncounted, same as a tool's own `{:error, :uncounted, text}` — a
  # malformed shape is a fact about the parse, not a choice the model made
  # among real options, and repeating it is bounded by the no-progress guard
  # rather than the mistake counter.
  defp do_execute(%ToolCall{} = call, state) do
    if well_formed_tool_name?(call.name) do
      dispatch_tool_call(call, state)
    else
      result = Messages.tool_result(call.id, malformed_tool_call_error(call.name, state), true)
      Parallel.emit_result_events(state, call, result)
      {result, state}
    end
  end

  defp dispatch_tool_call(%ToolCall{} = call, state) do
    ctx = %{state.ctx | tool_call_id: call.id}

    tool_meta =
      Telemetry.genai_meta(
        operation: "execute_tool",
        tool_name: call.name,
        tool_call_id: call.id,
        conversation_id: Map.get(state.meta, :conversation_id)
      )

    case Tools.find(state.tool_specs, call.name) do
      nil ->
        result = Messages.tool_result(call.id, unknown_tool_error(call.name, state), true)
        state = bump_mistake(state)
        Parallel.emit_result_events(state, call, result)
        {result, state}

      spec ->
        case safe_execute(tool_meta, spec, call, ctx) do
          {:ok, %{phase_transition: new_phase} = payload} when call.name == "plan_mode" ->
            # Phase transition sentinel — special-case only in the single-tool
            # runner, and ONLY for the plan_mode tool. Honouring the sentinel
            # from arbitrary tools would let any custom/MCP tool (including
            # ones marked read-only) smuggle a privilege escalation past the
            # permission gate; a non-plan_mode payload that happens to carry
            # the key falls through to the generic clause below and is merely
            # stringified. plan_mode itself is approval-gated in
            # `Permissions.check/3` before it ever executes.
            msg = Map.get(payload, :message, "phase -> #{new_phase}")
            state = %{state | ctx: %{state.ctx | phase: new_phase}}
            result = Messages.tool_result(call.id, to_string(msg))
            after_post_hook(state, call, result)

          {:ok, text, %{kind: kind, payload: payload}} ->
            # Tool returned the structured split — LLM-facing text plus a
            # UI payload hosts can render natively. The tool-result
            # message carries the text for the model; ui_payload tags it
            # for the next :tool_ui event.
            ui = %{kind: kind, payload: payload}
            result = Messages.tool_result(call.id, stringify(text), nil, ui)
            after_post_hook(state, call, result)

          {:ok, payload} ->
            result = Messages.tool_result(call.id, stringify(payload))
            after_post_hook(state, call, result)

          # A failure the model must READ but the loop must not SCORE.
          #
          # The tool result is byte-identical to any other error — `is_error:
          # true`, red in both UIs, `is_error: true` on the wire, masked by the
          # compactor, rejected by `Provenance` — so nothing downstream needs to
          # learn a third state. Only the counter changes: no `bump_mistake/1`,
          # and `any_tool_success?/1` already returns false for `is_error:
          # true`, so the turn is neither a success nor a mistake.
          #
          # The one caller today is `SpawnAgent` reporting a worker that ran out
          # of budget: a fact about the worker, not a mistake by the parent.
          {:error, :uncounted, text} ->
            result = Messages.tool_result(call.id, stringify(text), true)

            _ =
              ExAthena.Hooks.run_lifecycle(state.hooks, :PostToolUseFailure, %{
                tool_name: call.name,
                tool_use_id: call.id,
                reason: text
              })

            after_post_hook(state, call, result)

          {:error, reason} ->
            result = Messages.tool_result(call.id, "error: #{stringify(reason)}", true)
            state = bump_mistake(state)
            # PostToolUseFailure fires only on tool error; PostToolUse
            # fires on success (in after_post_hook below). Both ignore
            # `:deny` returns since it's too late, but `:halt` is honoured.
            _ =
              ExAthena.Hooks.run_lifecycle(state.hooks, :PostToolUseFailure, %{
                tool_name: call.name,
                tool_use_id: call.id,
                reason: reason
              })

            after_post_hook(state, call, result)

          {:halt, reason} ->
            {{:halt, reason}, state}

          other ->
            result = Messages.tool_result(call.id, "invalid tool return: #{inspect(other)}", true)
            state = bump_mistake(state)
            after_post_hook(state, call, result)
        end
    end
  end

  # A raising tool in the SERIAL path used to crash the whole loop process
  # (parallel tasks were already isolated) — e.g. edit with
  # `"replace_all": "true"` (string) raising FunctionClauseError, a typical
  # small-model arg shape. Exceptions become per-call errors.
  defp safe_execute(tool_meta, spec, call, ctx) do
    Telemetry.span([:ex_athena, :tool], tool_meta, fn ->
      ExAthena.Tool.Spec.execute(spec, call.arguments, ctx)
    end)
  rescue
    e -> {:error, "tool crashed: #{Exception.message(e)}"}
  end

  # Run PostToolUse hooks then emit events.
  # The payload includes `arguments` and `cwd` so hooks like
  # ImplicitDiagnostics can resolve the affected file.
  defp after_post_hook(state, call, result) do
    payload = %{
      result: result,
      arguments: call.arguments,
      cwd: state.ctx.cwd,
      tool_name: call.name
    }

    case ExAthena.Hooks.run_post_tool_use(state.hooks, call.name, payload, call.id) do
      {:halt, reason} ->
        {{:halt, reason}, state}

      {:augment, extra} ->
        [tr | rest] = result.tool_results
        augmented_tr = %{tr | content: tr.content <> "\n\n" <> extra}
        augmented = %{result | tool_results: [augmented_tr | rest]}
        emit_and_return(state, call, augmented)

      _ ->
        emit_and_return(state, call, result)
    end
  end

  defp emit_and_return(state, call, result) do
    Parallel.emit_result_events(state, call, result)
    {result, state}
  end

  # ── State helpers ─────────────────────────────────────────────────

  defp bump_mistake(%State{consecutive_mistakes: n} = state),
    do: %{state | consecutive_mistakes: n + 1}

  defp reset_mistakes(state), do: %{state | consecutive_mistakes: 0}

  # True when at least one tool message in the batch carries a non-error result.
  # `is_error` is nil on success and true on failure; nil != true covers both.
  defp any_tool_success?(messages) do
    Enum.any?(messages, fn
      %{tool_results: [%{is_error: err} | _]} -> err != true
      _ -> false
    end)
  end

  defp set_finish_reason(state, reason) do
    put_in(state.meta[:finish_reason], reason)
  end

  # ── The narrated stop (issue 258) ─────────────────────────────────

  # Doubles as the note's own header, so the flag is readable off the
  # transcript and nothing invisible rides along in the prompt.
  @narrated_stop_marker "[runtime: narrated-stop]"

  # A worker that ends a turn saying what it will do next ends its RUN, and
  # `SpawnAgent` hands the parent a success. Worker `subagent_J8xXdYDq` closed
  # "Writing the brief now." after 19 minutes and 608,954 input tokens, and no
  # brief was ever written.
  #
  # Scoped to workers on purpose. A top-level run's plain text goes to a human
  # who can answer it in the next turn, and the chat's own open-steps turn
  # covers a stop with its to-do list unfinished. Keeping this one behind
  # `parent_session_id` is also what stops the two from stacking on the same
  # halt.
  #
  # See `ExAthena.Loop.NarratedStop` for what the text has to look like, and
  # why the rule is narrow enough that an `explore` worker — whose deliverable
  # IS its final text — still stops on its first `:stop`.
  defp maybe_nudge_narration(%State{} = state, text) do
    if worker?(state) and not narrated_stop_nudged?(state) and NarratedStop.narrated?(text) do
      {:continue,
       %{
         state
         | messages: state.messages ++ [Messages.user(narrated_stop_note())],
           mode_state: Map.put(state.mode_state || %{}, :narrated_stop_nudged, true),
           meta: Map.delete(state.meta, :finish_reason)
       }}
    else
      :terminal
    end
  end

  defp worker?(%State{parent_session_id: psid}), do: is_binary(psid) and psid != ""

  # Once means once across a RESUME too. `mode_state` cannot carry that —
  # `Loop.run` rebuilds it over the stored messages — so the note names itself
  # and the transcript is read back, the same two-part flag the orchestrator's
  # gates use. `mode_state` stays as the in-run answer, because a compaction
  # can drop the note but not the flag.
  defp narrated_stop_nudged?(%State{} = state) do
    (state.mode_state || %{})[:narrated_stop_nudged] == true or
      Enum.any?(state.messages, fn
        %{role: :user, content: content} when is_binary(content) ->
          String.contains?(content, @narrated_stop_marker)

        _ ->
          false
      end)
  end

  # "Continue" is what the model already believes it is doing. The note has to
  # name the two outcomes that are acceptable instead — do it, or say it is not
  # done — because a worker at the end of its budget genuinely may not be able
  # to do it, and an honest "not done" is what lets the parent re-delegate.
  defp narrated_stop_note do
    @narrated_stop_marker <>
      " Your last turn ended by saying what you would do NEXT, without doing it. " <>
      "A turn with no tool call ends your run, so that work never happened and whoever " <>
      "delegated this is about to be told you finished. Take this turn and do one of two " <>
      "things:\n" <>
      "1. DO the thing you just described — call the tools that do it.\n" <>
      "2. Or hand back honestly: say plainly that it is NOT done, name what you did " <>
      "produce and exactly where it is, and say what remains, so it can be re-delegated.\n" <>
      "Do not describe a next action again — you will not be asked twice, and the next " <>
      "turn you end without a tool call is final."
  end

  defp stash_session_id(state, %{session_id: sid}) when is_binary(sid) and sid != "",
    do: put_in(state.meta[:provider_session_id], sid)

  defp stash_session_id(state, _response), do: state

  # ── Conclusions (see ExAthena.Conclusions) ────────────────────────

  # Emit the per-iteration {:conclusion, …} event and fold it into the
  # rolling ledger (recited at the request tail next turn). Disabled via
  # `conclusions: false` on the run.
  @ledger_size 10

  # Latest SUCCESSFUL todo_write list → state.meta[:todos] (Result.todos).
  defp record_todos(state, tool_calls, tool_messages) do
    successful_ids = successful_call_ids(tool_messages)

    tool_calls
    |> Enum.filter(&(&1.name == "todo_write" and MapSet.member?(successful_ids, &1.id)))
    |> List.last()
    |> case do
      nil -> state
      tc -> %{state | meta: Map.put(state.meta, :todos, List.wrap(tc.arguments["todos"]))}
    end
  end

  # The ids of the calls in this turn whose results were not errors.
  defp successful_call_ids(tool_messages) do
    tool_messages
    |> Enum.flat_map(fn
      %{role: :tool, tool_results: trs} when is_list(trs) -> trs
      _ -> []
    end)
    |> Enum.reject(&(&1.is_error == true))
    |> MapSet.new(& &1.tool_call_id)
  end

  defp record_conclusion(%State{meta: %{conclusions: false}} = state, _response, _calls),
    do: state

  defp record_conclusion(state, response, tool_calls) do
    case ExAthena.Conclusions.from_turn(
           response.text,
           response.thinking,
           Enum.map(tool_calls, & &1.name)
         ) do
      {:ok, %{text: text, source: source}} ->
        {text, source, state} = maybe_summarize_conclusion(state, text, source)
        entry = %{iteration: state.iterations, text: text, source: source}
        Events.emit(state.on_event, {:conclusion, entry})

        ledger = Enum.take((state.meta[:ledger] || []) ++ [entry], -@ledger_size)
        put_in(state.meta[:ledger], ledger)

      :none ->
        state
    end
  end

  # Optional (opt-in, `conclusion_summarizer: true`): distill a raw
  # thinking-blob conclusion into ONE finding sentence via a tool-less
  # micro-call through the GPU queue. Success upgrades the entry to
  # :stated (it IS a real conclusion now — persists in recitation);
  # any failure keeps the raw blob.
  defp maybe_summarize_conclusion(
         %State{meta: %{conclusion_summarizer: true}} = state,
         blob,
         :thinking
       ) do
    request = %ExAthena.Request{
      messages: [
        Messages.user(
          # `/no_think` disables reasoning (Qwen soft switch) — without it a
          # thinking model burns the whole budget inside <think> and returns
          # a one-word fragment ("ize", "learned"). Budget still covers a
          # stray think block on models that ignore the switch.
          "/no_think\nSummarize this reasoning into ONE sentence stating what was learned or " <>
            "decided (a finding, not an intention). Reply with ONLY the sentence:\n\n" <> blob
        )
      ],
      model: state.request_template && state.request_template.model,
      max_tokens: 256,
      temperature: 0.2,
      timeout_ms: 60_000
    }

    # Through the shared inference path: queue slot, chat telemetry, and
    # the micro-call's usage/cost folded onto the run's budget.
    # `chat_params: false` — a fixed 256-token utility call must not be
    # reshaped by conversational per-turn hooks. `starvation: :tolerate` —
    # a starved distillation is just a failed distillation (keep the blob);
    # it must not trigger the kernel's max_tokens escalation.
    result =
      Inference.call(state, request,
        purpose: :conclusion_distillation,
        starvation: :tolerate,
        chat_params: false
      )

    case result do
      {:ok, %{text: summary}, state} when is_binary(summary) ->
        s = String.trim(summary)
        # Quality gate: a thinking model that ignored /no_think returns a
        # one-word fragment ("Services", "intention") — WORSE than the raw
        # blob. Keep the summary only when it reads like a sentence;
        # otherwise fall back to the (readable) thinking blob.
        if sentence_like?(s), do: {s, :stated, state}, else: {blob, :thinking, state}

      {:ok, _response, state} ->
        {blob, :thinking, state}

      _ ->
        {blob, :thinking, state}
    end
  rescue
    _ -> {blob, :thinking, state}
  end

  defp maybe_summarize_conclusion(state, text, source), do: {text, source, state}

  defp sentence_like?(s) do
    String.length(s) >= 15 and length(String.split(s, ~r/\s+/, trim: true)) >= 3
  end

  # Manus-style recitation: replay the rolling conclusions ledger as an
  # EPHEMERAL message at the request tail — never persisted into
  # state.messages, so the transcript prefix stays append-only (KV-cache
  # friendly) and the reminder always sits in the model's most recent
  # attention span.
  defp recitation(%State{meta: %{conclusions: false}}, _room), do: []
  defp recitation(%State{meta: %{ledger: []}}, _room), do: []

  defp recitation(%State{meta: %{ledger: [_ | _] = ledger}} = state, room) do
    # The PREVIOUS turn's conclusion is already the most recent assistant
    # message in context — reciting it back invites recency-bias parroting
    # (a stale "waiting for user input" conclusion made the model claim it
    # was still waiting AFTER the answer arrived). Recite only the older
    # entries; the stall directive still considers the full ledger.
    last_iter = List.last(ledger).iteration

    older =
      ledger
      |> Enum.drop(-1)
      # Stale REASONING is a re-execution hazard: old "Let me check X…"
      # intents recited back can anchor the model into redoing completed
      # actions. Thinking-sourced entries age out after 3 iterations;
      # stated/tail findings persist (they're distilled facts).
      |> Enum.reject(fn e -> e.source == :thinking and last_iter - e.iteration > 3 end)

    # Whole thinking blobs live in the UI/failure digests; the per-turn
    # recitation carries a ~200-char excerpt (full blobs would prefill
    # ~2k extra tokens EVERY turn on a 1-slot GPU).
    lines = Enum.map(older, &"- (iteration #{&1.iteration}) #{recitation_text(&1)}")

    directive = ledger_directive(state, ledger)

    case fit_lines(lines, directive, room) do
      [] -> []
      kept -> [ledger_message(kept, directive)]
    end
  end

  defp recitation(_state, _room), do: []

  defp ledger_message(lines, directive) do
    Messages.user("""
    [progress ledger — runtime-generated reminder, not a user message]
    Conclusions so far:
    #{Enum.join(lines, "\n")}
    #{directive}\
    """)
  end

  # Issue 330. The notes after the last tool result are rebuilt every call. A
  # hybrid local model (Qwen3.5 family on Ollama or llama.cpp) reuses its cache
  # only from a checkpoint saved about 512 tokens before the end of the
  # previous prompt, so once these notes pass that distance the checkpoint
  # lands inside text the next call drops and the call reads its whole prompt
  # again. The ledger takes what room the other notes leave, dropping its
  # oldest conclusions first; the newest stays even when nothing fits, since
  # the wrap-up note near a budget's end alone fills most of the room.
  # Counted in bytes: notes full of paths and numbers run about 3 bytes a
  # token, so 1,200 bytes is about 400 tokens.
  # Measured on Ollama 0.40 with `qwen3.8:27b`: notes of 1,157 bytes let the
  # cached count grow every call, notes of 1,570 bytes cached nothing.
  @tail_note_bytes 1_200

  defp fit_lines(lines, _directive, :infinity), do: lines

  defp fit_lines([], _directive, _room), do: []
  defp fit_lines([_newest] = lines, _directive, _room), do: lines

  defp fit_lines([_oldest | newer] = lines, directive, room) do
    if bytes([ledger_message(lines, directive)]) <= room,
      do: lines,
      else: fit_lines(newer, directive, room)
  end

  defp bytes(messages), do: messages |> Enum.map(&byte_size(&1.content || "")) |> Enum.sum()

  defp recitation_text(%{source: :thinking, text: text}) do
    if String.length(text) > 200, do: String.slice(text, 0, 200) <> "…", else: text
  end

  defp recitation_text(%{text: text}), do: text

  # Magentic-One-style outer-loop response to a stall: when the last
  # conclusions are identical the agent is spinning — escalate the reminder
  # into a corrective instruction. Identical DERIVED texts ("ran bash") are
  # weak evidence — a busy worker yields them every turn while each call
  # differs — so those only escalate when the kernel's tool fingerprint
  # also says the turns were unproductive.
  defp ledger_directive(state, ledger) do
    # When the repetition is itself a research signal, the research note (which
    # rides earlier in the same request tail) carries the steer — don't ALSO
    # tell the model to "change strategy", or it gets contradictory nudges.
    if repeat_directive?(state, ledger) do
      """
      You are repeating yourself without making progress — change strategy NOW:
      stop exploratory commands, record/update your todo list (todo_write),
      and act on the next pending item (delegate it with spawn_agent if available).
      """
    else
      "Stay focused on the remaining work; do not repeat completed steps."
    end
  end

  # When the repetition is itself a research signal, the research note carries
  # the steer instead, so the model never gets both.
  defp repeat_directive?(state, ledger),
    do: ledger_repeated?(state, ledger) and not needs_research?(state)

  # Shared with the research rail (needs_research?/1). Identical DERIVED texts
  # ("ran bash") are weak evidence — only a stall when the kernel's fingerprint
  # also says the turns were unproductive.
  defp ledger_repeated?(state, ledger) do
    case Enum.take(ledger, -2) do
      [%{text: same, source: s1}, %{text: same, source: s2}] ->
        if s1 == :derived and s2 == :derived,
          do: state.unproductive_iterations > 0,
          else: true

      _ ->
        false
    end
  end

  # ── Research rail ─────────────────────────────────────────────────
  #
  # Deterministic "go online when local context runs out". When a planning/
  # investigation turn shows it lacks context — a failed page fetch,
  # a failed web_fetch, a recorded negative finding, or repetition — steer the model to web_search
  # (then web_fetch) instead of re-running the same local lookups. Pairs with
  # the prompt steering in the agent defs / mode addenda.

  # An empty grep, glob or read is how a model finds out where a feature does
  # NOT live in its own codebase; it says nothing about missing outside
  # knowledge (issue 331). A page fetch that failed does.
  @research_local_tools ~w(web_fetch)
  @max_research_searches 2
  @empty_result_re ~r/no matches|no files found|0 results|no results|not found/i

  # Ephemeral request-tail directive (cache-safe — never persisted). Only emitted
  # when a signal fires AND the over-search cap allows AND web_search is actually
  # in scope for this agent.
  defp research_note(state) do
    if needs_research?(state) do
      [
        Messages.user(
          "[runtime] Local context looks insufficient (a page fetch failed, you " <>
            "recorded a negative finding, or you are repeating yourself). Before continuing, " <>
            "call web_search with a focused query to find authoritative external information, " <>
            "then web_fetch the most relevant result. Do NOT re-run the same local glob/grep."
        )
      ]
    else
      []
    end
  end

  # The note is shown once per run (issue 331). A model that read it and went
  # on without searching has answered it; saying it again every turn only
  # costs thinking. `mark_research_noted/2` records the showing.
  defp needs_research?(state) do
    web_search_available?(state) and research_budget_left?(state) and
      not Map.get(state.meta, :research_noted, false) and
      (empty_local_result?(state) or negative_finding_signal?(state) or
         ledger_repeated_signal?(state))
  end

  defp mark_research_noted(state, true), do: state

  defp mark_research_noted(state, false) do
    if needs_research?(state),
      do: %{state | meta: Map.put(state.meta, :research_noted, true)},
      else: state
  end

  defp web_search_available?(%State{tool_specs: specs}),
    do: Enum.any?(specs, &(&1.name == "web_search"))

  # Over-search guard, derived purely from the transcript: once the agent has
  # already issued @max_research_searches web_search calls, stop nudging.
  defp research_budget_left?(%State{messages: messages}),
    do: count_tool_calls(messages, "web_search") < @max_research_searches

  # Signal A — the most recent tool turn's results include an empty/failed
  # local-context lookup (grep/glob/read/web_fetch).
  defp empty_local_result?(state) do
    state
    |> last_tool_results_with_names()
    |> Enum.any?(fn
      {name, %{is_error: err, content: content}} ->
        name in @research_local_tools and (err == true or empty_content?(content))

      _ ->
        false
    end)
  end

  defp empty_content?(content) do
    text = to_string(content)
    String.trim(text) == "" or Regex.match?(@empty_result_re, text)
  end

  # Signal B — the latest recorded conclusion is a negative finding.
  defp negative_finding_signal?(%State{meta: %{ledger: [_ | _] = ledger}}),
    do: ExAthena.Conclusions.negative_finding?(List.last(ledger).text)

  defp negative_finding_signal?(_state), do: false

  # Signal C — the ledger is repeating (shared with ledger_directive).
  defp ledger_repeated_signal?(%State{meta: %{ledger: [_ | _] = ledger}} = state),
    do: ledger_repeated?(state, ledger)

  defp ledger_repeated_signal?(_state), do: false

  defp last_tool_results_with_names(%State{messages: messages}) do
    name_by_id =
      messages
      |> Enum.flat_map(fn
        %Messages.Message{role: :assistant, tool_calls: tcs} when is_list(tcs) -> tcs
        _ -> []
      end)
      |> Map.new(fn tc -> {tc.id, tc.name} end)

    case Enum.find(Enum.reverse(messages), &match?(%Messages.Message{role: :tool}, &1)) do
      %Messages.Message{tool_results: results} when is_list(results) ->
        Enum.map(results, fn r -> {name_by_id[r.tool_call_id], r} end)

      _ ->
        []
    end
  end

  defp count_tool_calls(messages, name) do
    messages
    |> Enum.flat_map(fn
      %Messages.Message{role: :assistant, tool_calls: tcs} when is_list(tcs) -> tcs
      _ -> []
    end)
    |> Enum.count(&(&1.name == name))
  end

  # ── Request building ──────────────────────────────────────────────

  # Returns the request and the notes it carries that steer the model, as
  # `{kind, text}` pairs, so the loop can record what the model was told
  # (issue 351). The notes themselves stay off the transcript.
  defp build_request(state, handback?)

  defp build_request(state, false) do
    wrap_up = budget_note(state)
    research = research_note(state)
    notes = phase_note(state) ++ wrap_up ++ research
    ledger = recitation(state, @tail_note_bytes - bytes(notes))

    request = %{
      state.request_template
      | messages: state.messages ++ notes ++ ledger,
        tools: tool_schemas(state.tool_specs, state.capabilities),
        system_prompt: effective_system_prompt(state)
    }

    steers =
      tagged(:wrap_up, wrap_up) ++ tagged(:research, research) ++ ledger_steer(state, ledger)

    {request, steers}
  end

  # The handback turn (issue 237): the last turn of a worker's wall-clock
  # budget, reserved for its report.
  #
  # No tool schemas, and — for a provider without native tool calls, whose
  # toolset lives in the SYSTEM PROMPT — no tool protocol either. Dropping the
  # schemas alone would leave such a model a protocol and nothing to call, and
  # it would spend its last turn emitting `~~~tool_call` fences that nothing
  # runs. That costs one prefix-cache miss on the final turn, which is the
  # right trade for a report that arrives at all.
  #
  # The other tail notes go with them. The research note tells the model to
  # call `web_search`, which it no longer has; the wrap-up note offers a choice
  # between two states when there is no next turn to choose in; the phase note
  # steers work that is over. The conclusions ledger stays, because a small
  # model writing from memory writes a vague report — its own findings in front
  # of it are what make the report name files and commands. The instruction
  # goes last, where the model's attention is freshest.
  defp build_request(state, true) do
    note = Messages.user(BudgetPressure.handback_note(state))
    ledger = recitation(state, :infinity)

    request = %{
      state.request_template
      | messages: state.messages ++ ledger ++ [note],
        tools: nil,
        system_prompt: state.request_template.system_prompt
    }

    {request, ledger_steer(state, ledger) ++ tagged(:handback, [note])}
  end

  defp tagged(kind, messages), do: Enum.map(messages, &{kind, &1.content})

  # The ledger rides every request; only its stall form steers.
  defp ledger_steer(%State{meta: %{ledger: [_ | _] = ledger}} = state, [message]) do
    if repeat_directive?(state, ledger), do: [{:ledger_repeat, message.content}], else: []
  end

  defp ledger_steer(_state, _ledger), do: []

  defp emit_steers(state, steers) do
    Enum.each(steers, fn {kind, text} ->
      Events.emit(state.on_event, {:steer, %{kind: kind, text: text}})
    end)
  end

  # Budget wrap-up pressure (cache-safe tail): a finite-budget loop that keeps
  # gathering is cut off mid-exploration before it writes its report. Once it
  # enters the final stretch of ANY of its budgets — iterations, wall clock,
  # input tokens — push it to reduce scope and hand back what it could not
  # reach. See ExAthena.Loop.BudgetPressure for why all three, and why the
  # note names the todo list.
  defp budget_note(%State{} = state) do
    case BudgetPressure.note(state, System.monotonic_time(:millisecond)) do
      nil -> []
      note -> [Messages.user(note)]
    end
  end

  # Mode-supplied EPHEMERAL phase steering at the request tail (cache-safe:
  # the system prompt and transcript prefix stay byte-stable; only the tail
  # varies). Never persisted into state.messages.
  defp phase_note(%State{meta: %{phase_note: note}}) when is_binary(note) and note != "",
    do: [Messages.user(note)]

  defp phase_note(_state), do: []

  defp tool_schemas(modules, %{native_tool_calls: true} = caps),
    do: Tools.describe_for_provider(modules, compact: caps[:compact_tool_schemas] == true)

  defp tool_schemas(_modules, _caps), do: nil

  defp effective_system_prompt(%State{capabilities: %{native_tool_calls: true}} = state),
    do: state.request_template.system_prompt

  # Self-contained agents (Claude Code CLI) own their tool loop — never inject
  # the text-tagged protocol, or they roleplay both sides and echo fences.
  defp effective_system_prompt(%State{capabilities: %{self_contained_tools: true}} = state),
    do: state.request_template.system_prompt

  defp effective_system_prompt(state) do
    ExAthena.ToolCalls.augment_system_prompt(
      state.request_template.system_prompt,
      Tools.describe_for_prompt(state.tool_specs)
    )
  end

  # ── Provider dispatch: query vs stream ────────────────────────────

  # When the caller registered `on_event` and the provider supports
  # streaming, build a translating callback (provider `%Streaming.Event{}`
  # structs → Loop tuples like `{:content, chunk}`) plus a counters ref
  # tracking how many text/thinking deltas were forwarded, so do_iterate
  # can suppress the duplicate end-of-turn emission. Returns {nil, nil}
  # when streaming doesn't apply, which routes to one-shot `query/2`.
  #
  # Native-tool-call providers get execution-time {:tool_call} events from
  # the loop itself; non-native ones (e.g. claude_code with CLI-internal
  # tools) have no other source, so forward stream-level tool events. The
  # same non-native providers speak the TextTagged protocol — their tool
  # calls arrive as `~~~tool_call` fences inside the text deltas — so also
  # filter those fences out of the visible {:content, _} stream (the loop
  # surfaces the parsed calls as {:tool_call, _} events when it runs them).
  defp stream_callback(%State{on_event: on_event} = state)
       when is_function(on_event, 1) do
    if function_exported?(state.provider_mod, :stream, 3) do
      non_native = not (state.capabilities[:native_tool_calls] || false)

      Events.provider_stream_callback(on_event,
        forward_tool_events: non_native,
        filter_tool_fences: non_native
      )
    else
      {nil, nil}
    end
  end

  defp stream_callback(_state), do: {nil, nil}

  defp stringify(value) when is_binary(value), do: value
  defp stringify(value), do: inspect(value, pretty: true, limit: :infinity)

  # A tool name is a short single-line token. Anything else (a newline, XML
  # scraps like `</parameter`, a multi-KB blob) is not a wrong tool choice —
  # it is syntax the parser could not scope correctly, and no toolset lookup
  # or near-match suggestion is going to help the model recover from it.
  @tool_name_regex ~r/^[a-zA-Z0-9_.\-]{1,64}$/

  defp well_formed_tool_name?(name) when is_binary(name), do: Regex.match?(@tool_name_regex, name)
  defp well_formed_tool_name?(_name), do: false

  # A malformed name is answered with what was wrong plus one correct
  # example in the protocol this run actually speaks, so the repair takes
  # one turn instead of a guess at the toolset. Native-tool-call providers
  # never see this shape from the loop's own prompt — the "example" there is
  # just the rule the provider's own function-calling API already enforces.
  # Non-native providers were taught exactly one shape by
  # `ExAthena.ToolCalls.augment_system_prompt/2` (the `~~~tool_call` fence);
  # naming that shape again is the fix.
  defp malformed_tool_call_error(name, state) do
    example =
      if state.capabilities[:native_tool_calls] do
        "call the tool by its exact name only — a short token such as " <>
          ~s("read", never free text, markup or more than one line.)
      else
        "respond with the fenced shape your provider was taught:\n\n" <>
          "    ~~~tool_call\n" <>
          ~s[    {"name": "read", "arguments": {"path": "/foo/bar"}}\n] <>
          "    ~~~"
      end

    "malformed tool call: the tool name must be a short single-line token " <>
      ~s[(letters, digits, "_", ".", "-", max 64 chars) — got #{inspect(name)}. ] <>
      example
  end

  # A bare "unknown tool" gives small models nothing to act on — when the
  # name is a real builtin that just isn't in THIS loop's toolset (e.g. an
  # orchestrator hallucinating `read`), redirect to delegation instead of
  # letting it retry into the mistake cap.
  defp unknown_tool_error(name, state) do
    known_builtin? = Enum.any?(ExAthena.Tools.builtins(), &(&1.name() == name))
    can_delegate? = Tools.find(state.tool_specs, "spawn_agent") != nil

    cond do
      name in @helper_tools and state.meta[:helpers_off?] == true ->
        "helpers are switched off for this chat, so '#{name}' is not available. " <>
          "Do this step yourself with the tools you have."

      known_builtin? and can_delegate? ->
        "tool '#{name}' is not available to you — delegate this step to a worker " <>
          "via spawn_agent instead (workers have the full toolset)."

      known_builtin? ->
        "tool '#{name}' is not available in this phase. " <> toolset_hint(name, state)

      true ->
        "unknown tool: #{name}. " <> toolset_hint(name, state)
    end
  end

  # A bare rejection makes small models guess at other invented names rather
  # than re-read their own tool schemas — observed live as ten consecutive
  # `read_file` attempts, each burning a turn. Naming the toolset (plus the
  # nearest match) makes the error recoverable in one turn.
  #
  # 0.75 separates real near-misses (`read_file`→`read` 0.82,
  # `write_file`→`write` 0.83) from noise (`read_file`→`grep` 0.57).
  @suggest_min_similarity 0.75

  defp toolset_hint(name, state) do
    names = state.tool_specs |> Enum.map(& &1.name) |> Enum.sort()

    suggestion =
      case names do
        [] ->
          ""

        _ ->
          {score, best} =
            names |> Enum.map(&{String.jaro_distance(&1, name), &1}) |> Enum.max()

          if score >= @suggest_min_similarity, do: ~s( Did you mean "#{best}"?), else: ""
      end

    "Available tools: " <> Enum.join(names, ", ") <> "." <> suggestion
  end

  # ── Skill loading: the `skill` tool and the [skill: name] sentinel ──

  # Two entry points, one loader. A successful `skill` tool call and a
  # `[skill: name]` sentinel in the response text both end here, and the
  # body is appended as the same system message either way, so the model
  # sees it on the next iteration. Idempotent (already-loaded skills are
  # no-ops, whichever entry point loaded them first).
  #
  # An unknown name is silently ignored HERE because the tool already
  # answered it with the list of names that do exist; a sentinel naming a
  # skill that does not exist has no such channel, and the catalog in the
  # system prompt is the answer to it.
  defp maybe_attach_skills(%State{meta: meta} = state, text, tool_calls, tool_messages) do
    names =
      (Skills.extract_sentinels(text) ++ skill_tool_names(tool_calls, tool_messages))
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(Skills.loaded_skills(state.messages), &1))

    skills = meta |> Map.get(:skills, %{}) |> Skills.model_invocable()

    case Enum.flat_map(names, &activation(skills, &1)) do
      [] -> state
      msgs -> %{state | messages: state.messages ++ msgs}
    end
  end

  defp activation(skills, name) do
    case Skills.activation_message(skills, name) do
      {:ok, msg} -> [msg]
      {:error, _} -> []
    end
  end

  # Names asked for by a `skill` call that actually ran — a call the
  # permission gate denied, or one the tool refused, attaches nothing.
  defp skill_tool_names(tool_calls, tool_messages) do
    succeeded = successful_call_ids(tool_messages)
    skill_tool = SkillTool.name()

    for %ToolCall{name: ^skill_tool, id: id, arguments: %{"name" => name}} <- tool_calls,
        MapSet.member?(succeeded, id),
        is_binary(name),
        do: String.trim(name)
  end

  # Emit a {:thinking, text} loop event when the provider surfaced any
  # reasoning content. Skipped silently when the response has no thinking
  # (most providers, simple models, or when thinking was disabled).
  defp maybe_emit_thinking(on_event, %{thinking: text})
       when is_binary(text) and text != "" do
    Events.emit(on_event, {:thinking, text})
  end

  defp maybe_emit_thinking(_on_event, _response), do: :ok

  # Emit the end-of-turn {:content, text} only when there is actual text.
  # Tool-call-only turns (common for native-tool-call models that narrate in
  # the thinking channel) have none — emitting {:content, ""} would render
  # an empty assistant block in host UIs.
  defp maybe_emit_content(on_event, %{text: text}) when is_binary(text) and text != "" do
    Events.emit(on_event, {:content, text})
  end

  defp maybe_emit_content(_on_event, _response), do: :ok
end
