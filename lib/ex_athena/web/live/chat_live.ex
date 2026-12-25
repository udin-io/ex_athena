if ExAthena.Web.Packages.installed?() do
  defmodule ExAthena.Web.Live.ChatLive do
    use Phoenix.LiveView

    alias ExAthena.Chat.Permission
    alias ExAthena.Messages
    alias ExAthena.Messages.ContentPart
    alias ExAthena.Orchestrator.AgentInfo
    alias ExAthena.Web.FileLinks
    alias ExAthena.Web.Markdown
    alias ExAthena.Web.Sessions
    alias ExAthena.Web.{Trace, TraceComponents}
    alias Phoenix.LiveView.JS
    alias ExAthena.Tuning

    # Autosave cadence for an in-flight run. Must be declared before its use in
    # `handle_info(:autosave_session, _)` — module attributes are evaluated in
    # source order, and reading an undefined one yields nil.
    @autosave_interval_ms 5_000

    @providers [
      {"llama.cpp", "llamacpp"},
      {"Ollama", "ollama"},
      {"EXO", "exo"},
      {"Claude / Anthropic", "claude"},
      {"Claude Code", "claude_code"},
      {"OpenAI-compatible", "openai_compatible"},
      {"Gemini", "gemini"},
      {"OpenRouter", "openrouter"}
    ]
    # How much the chat may do without asking (issue 322), in place of the four
    # chat modes. See ExAthena.Chat.Permission.
    @permissions Enum.map(Permission.levels(), &{Permission.label(&1), Atom.to_string(&1)})

    # How many diff lines to show before truncating
    @max_diff_lines 300

    # ---------------------------------------------------------------------------
    # Lifecycle
    # ---------------------------------------------------------------------------

    @impl true
    def mount(params, _session, socket) do
      provider = default_provider()
      model = default_model(provider)
      # `/c/:session_id` carries a stable id across reconnects; `/` is a fresh id
      # (stamped into the URL by handle_params once connected).
      url_session_id = params["session_id"]
      session_id = url_session_id || unique_id()

      socket =
        assign(socket,
          # Session
          session_id: session_id,
          session_title: nil,
          session_created_at: DateTime.utc_now(),
          cwd: nil,
          sessions: [],
          recent_cwds: [],
          show_sessions: false,
          # Settings (gear) modal
          show_settings: false,
          settings_errors: %{},
          settings_saved: false,
          settings_values: ExAthena.Web.Settings.values(),
          # New-session modal
          show_modal: false,
          modal_path: "",
          modal_path_valid: false,
          # Model settings
          provider: provider,
          model: model,
          queue_slots: current_queue_slots(provider),
          permission: Atom.to_string(Permission.default()),
          available_models: [],
          # Current text in the model search box (server-filtered dropdown) and
          # whether the dropdown is open (focused). When closed the box shows the
          # selected `model`; when open it shows `model_query` as a search field.
          model_query: "",
          model_open: false,
          models_loading: false,
          providers: @providers,
          permissions: @permissions,
          # Conversation
          messages: [],
          pending_images: [],
          streaming: false,
          stream_text: "",
          stream_events: [],
          stream_tool_ui: %{},
          current_action: nil,
          # When the run calls the `ask_user` tool it pauses and we surface the
          # question here: %{tool_call_id, question, options}. Non-nil means the
          # loop is blocked waiting for the user — the input is re-enabled even
          # though `streaming` is still true.
          awaiting_question: nil,
          ex_messages: [],
          # Provider-side conversation id (e.g. Claude Code CLI session) from
          # the last Result — passed back as `resume:` on the next run.
          provider_session_id: nil,
          # How far the shared chat record had moved when this page last read
          # or wrote it (ExAthena.Chats.version/1).
          record_version: nil,
          notice: nil,
          # Stored tool UI payloads (diff/process/file) keyed by tool_call_id
          tool_uis: %{},
          expanded_uis: MapSet.new(),
          # Right-pane details stream: a chronological, append-only log of every
          # event in the session. Stored in REVERSE order (head = newest) for
          # O(1) prepends and O(1) "extend the last entry" merging during
          # streaming. `Enum.reverse/1` once at render time.
          details_stream: [],
          # The running turn's clock (issue 351): `mono` is the run's start on
          # the monotonic clock, `offset_ms` that start in ms since the session
          # was created. Each detail an event adds gets `at = offset_ms + (now -
          # mono)`, so times order within a run and place runs within the
          # session. Nil outside a run, and then nothing is stamped.
          run_clock: nil,
          # The assistant message id that streaming events are currently
          # attributed to. Set in start_agent_run; cleared in :athena_done.
          pending_assistant_msg_id: nil,
          # Details pane: tabbed (:overview | :log | :trace | :git | :terminal |
          # :files) plus a visibility toggle.
          details_tab: :overview,
          # Trace tab (issue 352): each helper's journal records, read when the
          # tab opens and on each autosave tick while it shows, and the mark
          # whose turns are open.
          trace_helpers: %{},
          trace_selected: nil,
          trace: nil,
          show_details: true,
          # Embedded terminals (Terminal tab). `terminals` is an ordered list
          # of %{id, title, status}; each renders its own xterm.js instance,
          # output streams to the client via push_event (no server buffer).
          terminals: [],
          active_terminal: nil,
          # Files tab (right pane): lazy-loaded directory tree + file viewer.
          # `root` is the open folder (absolute); `tree` maps a listed
          # directory's absolute path to its sorted entries (children are only
          # fetched when the directory is expanded); `expanded` holds the set of
          # currently expanded directory paths; `selected` the open file's path;
          # `content` the read file map (path/content/size/truncated/binary);
          # `error` a list/read failure atom.
          files: %{
            root: nil,
            tree: %{},
            expanded: MapSet.new(),
            selected: nil,
            content: nil,
            preview: false,
            error: nil
          },
          # Signed root for the /files/* routes (issue #269). Minted here, from
          # the cwd the user opened, so the browser never names its own root.
          # nil until a folder is open, which is also when nothing is linkable.
          file_links: nil,
          # Live orchestration snapshot (ExAthena.Orchestrator.Coordinator) for
          # the Overview tab. One coordinator per run; orchestrator_sid scopes
          # incoming updates to the current run.
          orchestrator: nil,
          orchestrator_sid: nil,
          # Agent id (as string) whose focus view is open in Overview; nil = tree.
          overview_focus: nil,
          # Expanded Overview sections ("task:<id>", "transcript:<agent>").
          # Server-owned: the 250 ms snapshot patches would strip a native
          # <details open> the user toggled client-side.
          ov_expanded: MapSet.new(),
          # Expanded chat thinking blocks (keyed by detail entry id) — same
          # morphdom problem: streaming re-renders strip user-toggled state.
          chat_expanded: MapSet.new(),
          gpu_stats: nil,
          # Git diff output (rendered in the Git tab)
          git_diff: nil,
          # Loading / status / errors
          page_loading: !connected?(socket),
          status: nil,
          # Pid bookkeeping retained for legacy assigns; run control now flows
          # through RunServer keyed by session_id, not a captured task pid.
          streaming_task_pid: nil,
          error: nil
        )

      socket =
        if connected?(socket) do
          send(self(), :load_sessions)
          # Re-attach to an in-flight run (reconnect) or reopen a persisted
          # session for this URL, before loading models for the resolved provider.
          socket = maybe_restore(socket, url_session_id)
          send(self(), {:load_models, socket.assigns.provider})
          assign(socket, models_loading: true)
        else
          socket
        end

      {:ok, socket}
    end

    @impl true
    def handle_params(params, _uri, socket) do
      # Stamp the stable session id into the URL once connected so a websocket
      # reconnect re-mounts with it (and can re-attach to a running RunServer).
      if is_nil(params["session_id"]) and connected?(socket) do
        {:noreply, push_session_url(socket)}
      else
        {:noreply, socket}
      end
    end

    # Connected-mount restore: re-attach to a live run if one is in flight for
    # this session id, otherwise reopen the persisted session. A `/` mount (no
    # url id) stays fresh — the URL is patched by handle_params.
    defp maybe_restore(socket, nil), do: socket

    defp maybe_restore(socket, id) do
      if ExAthena.Web.RunServer.running?(id) do
        reattach_run(socket, id)
      else
        case Sessions.load(id) do
          {:ok, data} -> assign_session_data(socket, data)
          {:error, _} -> socket
        end
      end
    end

    defp reattach_run(socket, id) do
      socket =
        case Sessions.load(id) do
          {:ok, data} -> assign_session_data(socket, data)
          {:error, _} -> socket
        end

      case ExAthena.Web.RunServer.attach(id, self()) do
        {:ok, snap} ->
          socket
          |> assign(run_clock: snapshot_clock(socket, snap))
          |> assign(
            streaming: snap.streaming,
            stream_text: snap.stream_text,
            current_action: snap.current_action,
            awaiting_question: snap.awaiting_question,
            pending_assistant_msg_id: snap.pending_assistant_msg_id
          )
          |> show_waiting(Map.get(snap, :waiting_messages, []))
          |> replay_run_events(snap)
          |> resubscribe_coordinator(snap.run_sid)
          # The autosave timer died with the previous LiveView pid — restart it
          # here or a reconnect silently stops persisting the rest of the run.
          |> then(fn s -> if snap.streaming, do: schedule_autosave(s), else: s end)

        {:error, :not_running} ->
          socket
      end
    end

    @doc """
    Append `msg`, or replace the existing message with the same id.

    `restore_open_turn/1` may already have put a placeholder for the in-flight
    turn into the list (a reload mid-run), and a blind append would then leave
    two messages sharing an id — a duplicate DOM id, which LiveView raises on.
    """
    @spec upsert_message([map()], map()) :: [map()]
    def upsert_message(messages, %{id: id} = msg) do
      if Enum.any?(messages, &(&1.id == id)) do
        Enum.map(messages, fn m -> if m.id == id, do: msg, else: m end)
      else
        messages ++ [msg]
      end
    end

    @doc """
    Reopen an assistant turn whose run never finished.

    Details are stamped with the assistant message's id from the first event
    onward, but the message itself was only appended when the run COMPLETED. A
    run that was killed, crashed, or is still in flight therefore leaves its
    details parented to a message that does not exist — and `message_items/2`
    matches on `message_id`, so every one of them renders nowhere. A session
    holding 118 saved entries opened as a blank screen.

    This synthesises the missing message from the details themselves, so an
    interrupted run shows the work it did instead of nothing.
    """
    @spec restore_open_turn(map()) :: map()
    def restore_open_turn(%{display_messages: messages, details_stream: details} = data)
        when is_list(messages) and is_list(details) do
      known = MapSet.new(messages, & &1.id)

      # details_stream is newest-first; reverse so orphans are appended in the
      # order their turns actually occurred.
      orphans =
        details
        |> Enum.reverse()
        |> Enum.map(& &1.message_id)
        |> Enum.uniq()
        |> Enum.reject(&(is_nil(&1) or MapSet.member?(known, &1)))

      %{data | display_messages: messages ++ Enum.map(orphans, &open_turn(&1, details))}
    end

    def restore_open_turn(data), do: data

    @doc """
    Recover tool rows that the durable save dropped, using each turn's
    `ex_snapshot` as the authority for what it actually ran.

    A turn's tool history is persisted twice and inconsistently. The live
    LiveView writes `tool_events`; `Sessions.persist_run_result/3` — the durable
    path, which runs whether or not a browser is attached — hardcodes
    `tool_events: []`. Reloading mid-run resets `details_stream` and rebuilds it
    from that empty field, so everything before the reload is lost and the
    truncated stream is written back over the full one. Each reload erodes it
    further.

    The full transcript survives regardless, because `ex_snapshot` holds the
    run's `ExAthena.Messages` verbatim. A real 23-iteration run
    (a3b95452ca35) kept 31 tool calls there while `details_stream` had 3, and
    its entire second turn had none — 16 delegated workers rendered as one line
    of prose.

    Only calls absent from the stream are added, so a complete turn is returned
    untouched and re-running this is a no-op.
    """
    @spec restore_details_stream(map()) :: map()
    def restore_details_stream(%{display_messages: messages, details_stream: details} = data)
        when is_list(messages) and is_list(details) do
      tool_uis = Map.get(data, :tool_uis, %{})
      present = MapSet.new(details, & &1.payload[:tool_call_id])

      # A turn's snapshot is the whole conversation up to that point, so a later
      # turn's snapshot re-contains every earlier call. Walk the turns
      # CHRONOLOGICALLY and accumulate what has been claimed, so each call is
      # attributed to the first turn that ran it rather than to every turn after
      # it. (Walking newest-first would credit the last turn with the entire run.)
      {by_message, _claimed} =
        Enum.map_reduce(messages, present, fn msg, claimed ->
          rows = snapshot_details(msg, tool_uis, claimed)
          ids = for r <- rows, r.type == :tool_call, do: r.payload.tool_call_id
          {{msg.id, rows}, Enum.into(ids, claimed)}
        end)

      # `details_stream` is newest-first, so emit the turns newest-first and put
      # each turn's recovered rows at its older end.
      recovered =
        by_message
        |> Enum.reverse()
        |> Enum.flat_map(fn {msg_id, rows} ->
          Enum.filter(details, &(&1.message_id == msg_id)) ++ rows
        end)

      parented = MapSet.new(messages, & &1.id)
      orphans = Enum.reject(details, &MapSet.member?(parented, &1.message_id))

      %{data | details_stream: recovered ++ orphans}
    end

    def restore_details_stream(data), do: data

    # Tool rows for `msg` that the stream is missing, newest-first.
    defp snapshot_details(%{role: :assistant, id: id} = msg, tool_uis, present) do
      case Map.get(msg, :ex_snapshot) do
        snapshot when is_list(snapshot) ->
          results =
            snapshot
            |> Enum.flat_map(&(&1.tool_results || []))
            |> Map.new(&{&1.tool_call_id, &1})

          # Walk STEPS, not a flat list of calls: a step whose calls are all
          # missing was never seen by the stream at all, so its reasoning is
          # missing too — and that is the only safe signal for recovering text,
          # which (unlike a tool call) carries no id to dedupe on. A step the
          # stream already has keeps whatever text it already has.
          snapshot
          |> Enum.filter(&(&1.role == :assistant and (&1.tool_calls || []) != []))
          |> Enum.flat_map(&step_rows(&1, id, present, results, tool_uis))
          |> Enum.reverse()

        _ ->
          []
      end
    end

    defp snapshot_details(_msg, _tool_uis, _present), do: []

    defp step_rows(step, msg_id, present, results, tool_uis) do
      calls = step.tool_calls || []
      missing = Enum.reject(calls, &MapSet.member?(present, &1.id))

      case missing do
        [] ->
          []

        _ ->
          text_rows =
            if length(missing) == length(calls), do: step_text_rows(step, msg_id), else: []

          text_rows ++ Enum.flat_map(missing, &recovered_rows(&1, msg_id, results, tool_uis))
      end
    end

    # Oldest-first within the step (the caller reverses): the model thinks, then
    # says something, then calls the tool — the order live delivery produces.
    defp step_text_rows(step, msg_id) do
      for {type, text} <- [thinking: step.reasoning, assistant_text: step.content],
          is_binary(text),
          String.trim(text) != "",
          do: new_detail(type, msg_id, %{text: text})
    end

    defp recovered_rows(call, msg_id, results, tool_uis) do
      result_row =
        case Map.get(results, call.id) do
          nil ->
            []

          r ->
            [
              new_detail(:tool_result, msg_id, %{
                tool_call_id: call.id,
                content: r.content,
                is_error: r.is_error
              })
            ]
        end

      ui_row =
        case Map.get(tool_uis, call.id) do
          nil -> []
          ui -> [new_detail(:tool_ui, msg_id, %{tool_call_id: call.id, ui: ui})]
        end

      [
        new_detail(:tool_call, msg_id, %{
          tool_call_id: call.id,
          name: call.name,
          arguments: call.arguments
        })
      ] ++ result_row ++ ui_row
    end

    defp open_turn(msg_id, details) do
      text =
        details
        |> Enum.reverse()
        |> Enum.filter(&(&1.message_id == msg_id and &1.type == :assistant_text))
        |> Enum.map_join("", &(&1.payload[:text] || ""))

      %{id: msg_id, role: :assistant, text: text, tool_events: [], status: nil}
    end

    @doc """
    Populate the sidebar's session list for the current working directory.

    The list used to be built ONLY by `open_cwd` and `toggle_sessions`, so
    opening a session by URL (or reloading the page on one) left `sessions` at
    its mount default of `[]` — an empty sidebar that had simply never been
    asked to build itself.

    `visibility` is `:auto` on a first load (open the panel when there is
    something to show) or `:keep` on a refresh, which must never open a panel
    the user closed nor close one they opened. `lister` takes the cwd and
    returns the headers (injected so this is testable without the filesystem).
    """
    @spec assign_session_list(
            Phoenix.LiveView.Socket.t(),
            (String.t() | nil -> [map()]),
            :auto | :keep
          ) ::
            Phoenix.LiveView.Socket.t()
    def assign_session_list(socket, lister, visibility \\ :auto) when is_function(lister, 1) do
      sessions = lister.(socket.assigns[:cwd])

      case visibility do
        :keep -> assign(socket, sessions: sessions)
        :auto -> assign(socket, sessions: sessions, show_sessions: sessions != [])
      end
    end

    # Headers for `cwd`, or every session when no directory is set yet.
    defp session_lister do
      fn
        nil -> Sessions.list()
        cwd -> Sessions.list_for_cwd(cwd)
      end
    end

    # Rebuild the part of the run this LiveView was not present for.
    #
    # The session restored from disk may already hold entries for the current
    # run (autosave persisted whatever the *previous* LiveView had received), so
    # that slice is dropped and rebuilt wholesale from RunServer's authoritative
    # history. Keying on the run's assistant message id leaves earlier turns
    # untouched and makes a repeated reattach idempotent — a flapping connection
    # can reattach many times without duplicating rows.
    @doc false
    def replay_run_events(socket, %{events: events, pending_assistant_msg_id: msg_id} = snap)
        when is_list(events) and events != [] do
      # Each event replays with the time RunServer saw it arrive, so a reattach
      # does not move the rebuilt rows to the moment of the reattach.
      times = Map.get(snap, :event_at) || List.duplicate(nil, length(events))

      socket
      |> update(:details_stream, fn stream ->
        Enum.reject(stream, &(&1.message_id == msg_id))
      end)
      # Rebuilt wholesale from the retained history, so every accumulator this
      # turn owns starts empty — otherwise replayed text lands on top of the
      # restored copy and the answer appears twice.
      |> assign(stream_events: [], stream_tool_ui: %{}, stream_text: "")
      |> then(
        &Enum.reduce(Enum.zip(events, times), &1, fn {event, at}, s ->
          apply_timed(s, event, run_time(s, at))
        end)
      )
    end

    def replay_run_events(socket, _snap), do: socket

    defp resubscribe_coordinator(socket, nil), do: socket

    defp resubscribe_coordinator(socket, run_sid) do
      case ExAthena.Orchestrator.Coordinator.subscribe(run_sid, self()) do
        {:ok, snapshot} -> assign(socket, orchestrator: snapshot, orchestrator_sid: run_sid)
        {:error, _} -> assign(socket, orchestrator_sid: run_sid)
      end
    end

    # ---------------------------------------------------------------------------
    # User events
    # ---------------------------------------------------------------------------

    @impl true
    def handle_event("send", %{"text" => text}, socket) do
      text = String.trim(text)

      cond do
        # A run is paused on an `ask_user` question — route this as the answer
        # back into the blocked tool instead of starting a new run. An approval
        # is answered only by its buttons: text typed while one waits is a
        # message for the chat, never an "Allow".
        socket.assigns.awaiting_question != nil and text != "" and
            not approval?(socket.assigns.awaiting_question) ->
          socket |> follow_new_output() |> answer_question(text)

        text == "" and socket.assigns.pending_images == [] ->
          {:noreply, socket}

        # A message typed while the chat runs reaches the run (issue 323): it
        # shows as waiting until the run takes it at its next turn.
        socket.assigns.streaming and text != "" ->
          {:noreply, queue_message(socket, text)}

        socket.assigns.streaming ->
          {:noreply, socket}

        is_nil(socket.assigns.cwd) ->
          {:noreply, socket}

        true ->
          case chat_free(socket) do
            :ok ->
              case socket |> follow_new_output() |> fork_if_moved() do
                {:ok, socket} -> start_agent_run(socket, text)
                {:error, socket} -> {:noreply, socket}
              end

            :busy ->
              {:noreply,
               assign(socket,
                 error:
                   "Another window is running a reply in this chat. Wait for it, then send again."
               )}
          end
      end
    end

    def handle_event("answer_option", %{"option" => value}, socket) do
      # phx-value-option (not -value): a <button>'s native empty value property
      # would otherwise override phx-value-value and send a blank answer.
      if socket.assigns.awaiting_question,
        do: answer_question(socket, value),
        else: {:noreply, socket}
    end

    def handle_event("attach_image", %{"data" => data, "type" => type}, socket) do
      image = %{data: data, media_type: type}
      {:noreply, update(socket, :pending_images, &(&1 ++ [image]))}
    end

    def handle_event("remove_image", %{"index" => idx}, socket) do
      idx = if is_binary(idx), do: String.to_integer(idx), else: idx

      {:noreply,
       assign(socket, pending_images: List.delete_at(socket.assigns.pending_images, idx))}
    end

    # Stop is a termination, so it goes through the SAME path a completed run
    # does: the run server persists what was produced and broadcasts
    # `{:athena_done, _}`, and `handle_info/2` renders and saves it. Clearing the
    # stream here instead — which is what this did — threw away the richer
    # version only the LiveView holds, and nilling `pending_assistant_msg_id`
    # left nothing to attribute the remains to. `streaming` deliberately stays
    # true: the completion clause is a no-op once it is false, so flipping it
    # here would swallow the stop's own result.
    def handle_event("stop", _params, socket) do
      case ExAthena.Web.RunServer.stop_run(socket.assigns.session_id) do
        :ok ->
          {:noreply, assign(socket, current_action: "stopping…")}

        # Nothing left to answer us — tidy up locally or the composer stays
        # disabled with no run to end it.
        {:error, :not_running} ->
          {:noreply,
           assign(socket,
             streaming: false,
             streaming_task_pid: nil,
             stream_text: "",
             stream_events: [],
             stream_tool_ui: %{},
             current_action: nil,
             awaiting_question: nil,
             pending_assistant_msg_id: nil
           )}
      end
    end

    # --- Settings (gear) modal ---
    #
    # The rails these edit were tuned against one local model; every different
    # model wanted different numbers, and changing one meant editing source.

    def handle_event("show_settings", _params, socket) do
      {:noreply,
       assign(socket,
         show_settings: true,
         settings_errors: %{},
         settings_saved: false,
         settings_values: ExAthena.Web.Settings.values()
       )}
    end

    def handle_event("cancel_settings", _params, socket) do
      {:noreply, assign(socket, show_settings: false)}
    end

    def handle_event("save_settings", params, socket) do
      case ExAthena.Web.Settings.save(Map.delete(params, "_target")) do
        {:ok, _applied} ->
          {:noreply,
           assign(socket,
             settings_errors: %{},
             settings_saved: true,
             settings_values: ExAthena.Web.Settings.values()
           )}

        {:error, errors} ->
          # Re-read rather than echoing the submission: the valid fields were
          # applied, so the form must show what actually took effect, not what
          # was typed into the box that failed.
          {:noreply,
           assign(socket,
             settings_errors: errors,
             settings_saved: false,
             settings_values: ExAthena.Web.Settings.values()
           )}
      end
    end

    def handle_event("reset_settings", _params, socket) do
      :ok = ExAthena.Web.Settings.reset()

      {:noreply,
       assign(socket,
         settings_errors: %{},
         settings_saved: true,
         settings_values: ExAthena.Web.Settings.values()
       )}
    end

    # --- New-session modal ---

    def handle_event("show_modal", _params, socket) do
      {:noreply, assign(socket, show_modal: true, modal_path: "", modal_path_valid: false)}
    end

    def handle_event("cancel_modal", _params, socket) do
      {:noreply, assign(socket, show_modal: false)}
    end

    def handle_event("modal_path_change", %{"path" => path}, socket) do
      path = String.trim(path)

      {:noreply,
       assign(socket, modal_path: path, modal_path_valid: path != "" and File.dir?(path))}
    end

    def handle_event("tab_complete", %{"path" => path}, socket) do
      completed = complete_path(path)
      valid = completed != "" and File.dir?(completed)

      socket =
        socket
        |> assign(modal_path: completed, modal_path_valid: valid)
        |> push_event("tab_fill", %{value: completed})

      {:noreply, socket}
    end

    def handle_event("create_session", %{"path" => path}, socket) do
      path = String.trim(path)

      if File.dir?(path) do
        Sessions.touch_recent(path)

        {:noreply,
         socket
         |> assign_cwd(path)
         |> assign(
           session_id: unique_id(),
           session_title: nil,
           session_created_at: DateTime.utc_now(),
           messages: [],
           pending_images: [],
           ex_messages: [],
           tool_uis: %{},
           expanded_uis: MapSet.new(),
           details_stream: [],
           pending_assistant_msg_id: nil,
           git_diff: nil,
           status: nil,
           error: nil,
           show_modal: false,
           modal_path: "",
           modal_path_valid: false,
           recent_cwds: Sessions.list_recent()
         )
         |> push_session_url()}
      else
        {:noreply, assign(socket, modal_path_valid: false)}
      end
    end

    def handle_event("open_recent", %{"cwd" => cwd}, socket) do
      if File.dir?(cwd) do
        Sessions.touch_recent(cwd)
        sessions = Sessions.list_for_cwd(cwd)

        {:noreply,
         socket
         |> assign_cwd(cwd)
         |> assign(
           session_id: unique_id(),
           session_title: nil,
           session_created_at: DateTime.utc_now(),
           messages: [],
           pending_images: [],
           ex_messages: [],
           tool_uis: %{},
           expanded_uis: MapSet.new(),
           details_stream: [],
           pending_assistant_msg_id: nil,
           git_diff: nil,
           status: nil,
           error: nil,
           sessions: sessions,
           show_sessions: sessions != [],
           recent_cwds: Sessions.list_recent()
         )
         |> push_session_url()}
      else
        {:noreply, assign(socket, error: "Directory no longer exists: #{cwd}")}
      end
    end

    def handle_event("remove_recent", %{"cwd" => cwd}, socket) do
      Sessions.remove_recent(cwd)
      {:noreply, assign(socket, recent_cwds: Sessions.list_recent())}
    end

    def handle_event("clear", _params, socket) do
      {:noreply,
       socket
       |> assign(
         session_id: unique_id(),
         session_title: nil,
         session_created_at: DateTime.utc_now(),
         messages: [],
         pending_images: [],
         ex_messages: [],
         tool_uis: %{},
         expanded_uis: MapSet.new(),
         details_stream: [],
         pending_assistant_msg_id: nil,
         status: nil,
         error: nil,
         stream_text: "",
         stream_events: [],
         stream_tool_ui: %{},
         current_action: nil
       )
       |> push_session_url()}
    end

    def handle_event("set_provider", %{"value" => provider}, socket) do
      model = default_model(provider)
      send(self(), {:load_models, provider})

      {:noreply,
       assign(socket,
         provider: provider,
         model: model,
         model_query: "",
         model_open: false,
         available_models: [],
         models_loading: true,
         queue_slots: current_queue_slots(provider),
         # The resume id belongs to the previous provider's conversation.
         provider_session_id: nil
       )}
    end

    def handle_event("focus_agent", %{"id" => id}, socket) do
      {:noreply, assign(socket, overview_focus: id)}
    end

    def handle_event("unfocus_agent", _params, socket) do
      {:noreply, assign(socket, overview_focus: nil)}
    end

    def handle_event("ov_toggle", %{"key" => key}, socket) do
      {:noreply, assign(socket, ov_expanded: toggle_member(socket.assigns.ov_expanded, key))}
    end

    def handle_event("chat_toggle", %{"key" => key}, socket) do
      {:noreply, assign(socket, chat_expanded: toggle_member(socket.assigns.chat_expanded, key))}
    end

    def handle_event("set_queue_slots", %{"value" => value}, socket) do
      case Integer.parse(value) do
        {n, _} when n > 0 ->
          provider_atom = safe_atom(socket.assigns.provider, :llamacpp)
          :ok = ExAthena.Config.set_request_queue_max_depth(provider_atom, n)
          {:noreply, assign(socket, queue_slots: n)}

        _ ->
          {:noreply, socket}
      end
    end

    def handle_event("set_model", params, socket) do
      # Combobox options send "model" (phx-value-model); the free-type input's
      # phx-blur and the form's phx-submit (Enter) send "value". A blank value is
      # ignored so the current model is never wiped to "".
      {:noreply, commit_model(socket, params["model"] || params["value"])}
    end

    # Focusing the box turns it into a search field: open the list and clear the
    # query so the full (capped) model list is browsable; typing narrows it.
    def handle_event("open_models", _params, socket) do
      {:noreply, assign(socket, model_open: true, model_query: "")}
    end

    # Closing commits the typed text (not just closes) so a free-typed model name
    # — e.g. an Ollama cloud model like "glm-5.2-cloud" that isn't in the list —
    # actually takes effect. A blank query just closes, preserving the model.
    def handle_event("close_models", _params, socket) do
      {:noreply, commit_model(socket, socket.assigns.model_query)}
    end

    def handle_event("filter_models", %{"value" => query}, socket) do
      {:noreply, assign(socket, model_query: query, model_open: true)}
    end

    # The picked level also reaches the run going in this chat, so its next
    # tool call follows it. Only this LiveView's own session id names the run.
    def handle_event("set_permission", %{"value" => level}, socket) do
      level = Permission.parse(level)
      _ = ExAthena.Web.RunServer.set_permission(socket.assigns.session_id, level)
      {:noreply, assign(socket, permission: Atom.to_string(level))}
    end

    def handle_event("toggle_sessions", _params, socket) do
      show = !socket.assigns.show_sessions

      socket =
        if show,
          do: assign_session_list(socket, session_lister(), :keep),
          else: socket

      {:noreply, assign(socket, show_sessions: show)}
    end

    def handle_event("new_session", _params, socket) do
      # Start a new conversation in the same working directory
      {:noreply,
       socket
       |> assign(
         session_id: unique_id(),
         session_title: nil,
         session_created_at: DateTime.utc_now(),
         messages: [],
         pending_images: [],
         ex_messages: [],
         provider_session_id: nil,
         tool_uis: %{},
         expanded_uis: MapSet.new(),
         details_stream: [],
         pending_assistant_msg_id: nil,
         status: nil,
         error: nil
       )
       |> push_session_url()}
    end

    def handle_event("load_session", %{"id" => id}, socket) do
      case Sessions.load(id) do
        {:ok, data} ->
          if cwd = Map.get(data, :cwd, socket.assigns.cwd), do: Sessions.touch_recent(cwd)

          {:noreply,
           socket
           |> assign_session_data(data)
           |> assign(show_sessions: false)
           |> push_session_url()}

        {:error, reason} ->
          {:noreply, assign(socket, error: "Failed to load session: #{inspect(reason)}")}
      end
    end

    def handle_event("delete_session", %{"id" => id}, socket) do
      Sessions.delete(id)
      {:noreply, assign(socket, sessions: Sessions.list())}
    end

    def handle_event("fork_at", %{"msg_id" => msg_id}, socket) do
      idx = Enum.find_index(socket.assigns.messages, &(&1.id == msg_id))

      case idx do
        nil ->
          {:noreply, socket}

        n ->
          forked_messages = Enum.take(socket.assigns.messages, n + 1)
          # Use the ex_snapshot stored on the target assistant message
          ex_messages =
            forked_messages
            |> Enum.reverse()
            |> Enum.find_value(fn msg -> Map.get(msg, :ex_snapshot) end)
            |> case do
              nil -> socket.assigns.ex_messages
              snap -> snap
            end

          # The shared record forks too, so the copy names the chat it came from.
          new_id =
            with {:ok, step} <- record_step(socket.assigns.session_id, ex_messages),
                 {:ok, %{id: id}} <- ExAthena.Chats.fork(socket.assigns.session_id, step: step) do
              id
            else
              _ -> unique_id()
            end

          title = derive_title(forked_messages)
          details_stream = hydrate_details_stream(forked_messages, socket.assigns.tool_uis)

          {:noreply,
           socket
           |> assign(
             session_id: new_id,
             session_title: title,
             session_created_at: DateTime.utc_now(),
             messages: forked_messages,
             pending_images: [],
             ex_messages: ex_messages,
             # A fork rewinds the transcript; the provider-side session has
             # moved past that point, so it can't be resumed.
             provider_session_id: nil,
             details_stream: details_stream,
             pending_assistant_msg_id: nil,
             status: nil,
             error: nil,
             stream_text: "",
             stream_events: [],
             stream_tool_ui: %{},
             current_action: nil,
             show_sessions: false,
             record_version: nil
           )
           |> save_session()
           |> push_session_url()}
      end
    end

    def handle_event("rewind_to", %{"msg_id" => msg_id}, socket) do
      a = socket.assigns

      with {:idle, false} <- {:idle, a[:streaming] == true},
           {:current, true} <- {:current, current?(a)},
           n when is_integer(n) <- Enum.find_index(a.messages, &(&1.id == msg_id)),
           kept = Enum.take(a.messages, n + 1),
           ex_messages = snapshot_up_to(kept, a.ex_messages),
           {:ok, step} <- record_step(a.session_id, ex_messages),
           {:ok, result} <- ExAthena.Chats.rewind(a.session_id, step) do
        {:noreply,
         socket
         |> assign(
           messages: kept,
           ex_messages: ex_messages,
           provider_session_id: nil,
           details_stream: hydrate_details_stream(kept, a.tool_uis),
           pending_assistant_msg_id: nil,
           error: rewind_failures(result.files_failed),
           notice: "Went back to this reply and put back #{result.files_restored} file(s)."
         )
         |> save_session()}
      else
        {:idle, true} ->
          {:noreply, assign(socket, error: "Wait for the reply to finish first.")}

        {:current, false} ->
          {:noreply,
           assign(socket,
             error:
               "This chat went on in another window. Open it again from the list before you rewind."
           )}

        {:error, :busy} ->
          {:noreply, assign(socket, error: "Wait for the reply to finish first.")}

        _ ->
          {:noreply, assign(socket, error: "This reply cannot be rewound to.")}
      end
    end

    def handle_event("toggle_ui", %{"id" => tool_call_id}, socket) do
      expanded =
        if MapSet.member?(socket.assigns.expanded_uis, tool_call_id) do
          MapSet.delete(socket.assigns.expanded_uis, tool_call_id)
        else
          MapSet.put(socket.assigns.expanded_uis, tool_call_id)
        end

      {:noreply, assign(socket, expanded_uis: expanded)}
    end

    def handle_event("focus_detail", %{"id" => tool_call_id}, socket) do
      # Clicking a tool one-liner in the messages pane should reveal the Log tab.
      {:noreply,
       socket
       |> assign(show_details: true, details_tab: :log)
       |> push_event("focus-detail", %{tool_call_id: tool_call_id})}
    end

    def handle_event("toggle_details", _params, socket) do
      {:noreply, assign(socket, show_details: !socket.assigns.show_details)}
    end

    def handle_event("switch_details_tab", %{"tab" => tab}, socket)
        when tab in ~w(overview log trace git terminal files) do
      tab = String.to_existing_atom(tab)

      git_diff =
        if tab == :git, do: fetch_git_diff(socket.assigns.cwd), else: socket.assigns.git_diff

      socket = assign(socket, details_tab: tab, show_details: true, git_diff: git_diff)

      socket =
        cond do
          tab == :trace ->
            load_trace_helpers(socket)

          # Opening the Terminal tab with no terminals yet spawns the first one.
          tab == :terminal and socket.assigns.terminals == [] ->
            open_terminal(socket)

          # Opening the Files tab with no tree yet: list the root once and
          # expand it so the top level is visible.
          tab == :files and socket.assigns.files.root == nil and not is_nil(socket.assigns.cwd) ->
            files_list_root(socket)

          # Re-activating the tab: the panel was display:none, so re-fit xterm
          # to the (now visible) pane width.
          tab == :terminal ->
            push_event(socket, "term_fit", %{})

          true ->
            socket
        end

      {:noreply, socket}
    end

    # A mark id is one the trace itself drew; anything else selects nothing.
    def handle_event("trace_select", %{"mark" => mark}, socket) when is_binary(mark) do
      selected = if socket.assigns.trace_selected == mark, do: nil, else: mark
      {:noreply, assign(socket, trace_selected: selected)}
    end

    # Save the open chat's trace (issue 353). Built from this page's own
    # session, never from an id the browser sends.
    def handle_event("trace_save", _params, socket) do
      {name, html} = trace_file(socket.assigns)
      {:noreply, push_event(socket, "trace-download", %{name: name, html: html})}
    end

    def handle_event("term_new", _params, socket) do
      {:noreply, open_terminal(socket)}
    end

    def handle_event("term_select", %{"id" => id}, socket) do
      {:noreply, assign(socket, active_terminal: id)}
    end

    def handle_event("term_input", %{"id" => id, "data" => data}, socket) do
      ExAthena.Terminal.Server.input(id, data)
      {:noreply, socket}
    end

    def handle_event("term_resize", %{"id" => id, "cols" => cols, "rows" => rows}, socket) do
      ExAthena.Terminal.Server.resize(id, rows, cols)
      {:noreply, socket}
    end

    # The xterm hook mounted (or reconnected) — replay the captured scrollback.
    def handle_event("term_ready", %{"id" => id}, socket) do
      ExAthena.Terminal.Server.replay(id)
      {:noreply, socket}
    end

    def handle_event("term_stop", %{"id" => id}, socket) do
      {:noreply, close_terminal(socket, id)}
    end

    def handle_event("term_stop_all", _params, socket) do
      socket =
        Enum.reduce(socket.assigns.terminals, socket, fn t, acc -> close_terminal(acc, t.id) end)

      {:noreply, socket}
    end

    # ── Files tab ──────────────────────────────────────────────────────

    # Toggle a directory in the tree. Collapsing is pure state (no I/O);
    # expanding lazily lists the directory and stores its entries under its
    # absolute path in `files.tree`. Re-expanding a directory whose children
    # are already cached is pure state as well — no second listing.
    def handle_event("files_toggle", %{"path" => path}, socket) do
      cwd = socket.assigns.cwd
      files = socket.assigns.files

      if MapSet.member?(files.expanded, path) do
        {:noreply,
         assign(socket,
           files: %{files | expanded: MapSet.delete(files.expanded, path), error: nil}
         )}
      else
        if Map.has_key?(files.tree, path) do
          {:noreply,
           assign(socket,
             files: %{files | expanded: MapSet.put(files.expanded, path), error: nil}
           )}
        else
          case ExAthena.Web.Files.list_dir(cwd, path) do
            {:ok, entries} ->
              {:noreply,
               assign(socket,
                 files: %{
                   files
                   | tree: Map.put(files.tree, path, entries),
                     expanded: MapSet.put(files.expanded, path),
                     error: nil
                 }
               )}

            {:error, reason} ->
              {:noreply, assign(socket, files: %{files | error: reason})}
          end
        end
      end
    end

    # Also reached from a path link inside a report (issue #269), where the
    # Files tab is not already open — so this shows it rather than updating a
    # pane the user cannot see.
    def handle_event("files_open", %{"path" => path}, socket) do
      cwd = socket.assigns.cwd
      socket = assign(socket, details_tab: :files, show_details: true)

      case ExAthena.Web.Files.read_file(cwd, path) do
        {:ok, content} ->
          files = socket.assigns.files
          selected = Path.expand(path, cwd)

          {:noreply,
           assign(socket,
             files: %{
               files
               | selected: selected,
                 content: content,
                 preview: false,
                 error: nil
             }
           )}

        {:error, reason} ->
          files = socket.assigns.files

          {:noreply,
           assign(socket,
             files: %{files | selected: nil, content: nil, preview: false, error: reason}
           )}
      end
    end

    # Swap the open file between its source and a rendered, sandboxed preview.
    def handle_event("files_toggle_preview", _params, socket) do
      files = socket.assigns.files
      {:noreply, assign(socket, files: %{files | preview: not files.preview})}
    end

    def handle_event("files_close", _params, socket) do
      files = socket.assigns.files

      {:noreply,
       assign(socket, files: %{files | selected: nil, content: nil, preview: false, error: nil})}
    end

    # Collapse every expanded directory. Pure state — the cached listings in
    # `files.tree` are kept so re-expanding stays instant.
    def handle_event("files_collapse_all", _params, socket) do
      files = socket.assigns.files
      {:noreply, assign(socket, files: %{files | expanded: MapSet.new(), error: nil})}
    end

    def handle_event("refresh_git_diff", _params, socket) do
      {:noreply, assign(socket, git_diff: fetch_git_diff(socket.assigns.cwd))}
    end

    # ---------------------------------------------------------------------------
    # Internal messages
    # ---------------------------------------------------------------------------

    @impl true
    def handle_info(:load_sessions, socket) do
      {:noreply, assign(socket, recent_cwds: Sessions.list_recent())}
    end

    # Raw PTY bytes from a Terminal.Server → the matching xterm hook (base64
    # so arbitrary control bytes survive JSON transport).
    def handle_info({:term_output, id, data}, socket) do
      {:noreply, push_event(socket, "term_out", %{id: id, b64: Base.encode64(data)})}
    end

    def handle_info({:term_exit, id, code}, socket) do
      socket =
        push_event(socket, "term_out", %{
          id: id,
          b64: Base.encode64("\r\n[process exited #{code}]\r\n")
        })

      terminals =
        Enum.map(socket.assigns.terminals, fn
          %{id: ^id} = t -> %{t | status: :exited}
          t -> t
        end)

      {:noreply, assign(socket, terminals: terminals)}
    end

    def handle_info({:load_models, provider}, socket) do
      pid = self()
      Task.start(fn -> send(pid, {:models_loaded, fetch_models(provider)}) end)
      {:noreply, socket}
    end

    def handle_info({:models_loaded, models}, socket) do
      # If the current model isn't one the provider reports, select the first one
      # so we never send a stale/foreign model id (e.g. an Ollama name to Claude).
      model =
        if socket.assigns.model in models or models == [],
          do: socket.assigns.model,
          else: List.first(models)

      {:noreply, assign(socket, available_models: models, models_loading: false, model: model)}
    end

    def handle_info({:athena, event}, socket) do
      socket = apply_timed(socket, event, run_time(socket, :now))

      # A text or thinking delta comes once per token and moves no mark; the
      # trace is rebuilt on every other event (issue 352).
      socket =
        if match?({kind, _} when kind in [:content, :thinking], event),
          do: socket,
          else: refresh_trace(socket)

      {:noreply, socket}
    end

    # Keep the persisted session current while a run is in flight. Stops
    # rescheduling itself once the run ends — the completion save in
    # `{:athena_done, _}` writes the final state.
    def handle_info(:autosave_session, socket) do
      if socket.assigns.streaming do
        sig = session_signature(socket.assigns)

        socket =
          if sig == socket.assigns[:session_sig] do
            socket
          else
            socket |> save_session() |> assign(session_sig: sig)
          end

        # Helpers write their journals as they go; re-read them while the Trace
        # tab shows, so their lanes fill in during the run.
        socket =
          if socket.assigns.details_tab == :trace, do: load_trace_helpers(socket), else: socket

        Process.send_after(
          self(),
          :autosave_session,
          Tuning.get(:ui, :autosave_interval_ms, @autosave_interval_ms)
        )

        {:noreply, socket}
      else
        {:noreply, assign(socket, autosave_on: false)}
      end
    end

    # Batched orchestration snapshots (≤ ~4/s) from the run's coordinator.
    # Scoped to the current run — late updates from a previous run are dropped.
    def handle_info({:orchestrator_update, sid, snapshot}, socket) do
      if sid == socket.assigns.orchestrator_sid do
        {:noreply,
         assign(socket, orchestrator: snapshot, gpu_stats: gpu_stats(socket.assigns.provider))}
      else
        {:noreply, socket}
      end
    end

    # The `ask_user` tool paused the run and wants an answer. Surface the
    # question, log it, and re-enable the input (see the `disabled` guard on the
    # textarea). The run task stays alive, blocked in `receive`, until the user's
    # answer is routed back via `answer_question/2`.
    def handle_info({:athena_ask_user, question}, socket) do
      detail =
        :ask_user
        |> new_detail(socket.assigns.pending_assistant_msg_id, %{
          question: question.question,
          options: Map.get(question, :options, [])
        })
        |> stamp_now(socket)

      {:noreply,
       socket
       |> assign(awaiting_question: question, current_action: nil)
       |> update(:details_stream, &[detail | &1])
       |> push_event("focus-chat-input", %{})}
    end

    # Messages the run never took (or took, then lost to a Stop): off the
    # thread, back into the composer.
    def handle_info({:athena_unsent, texts}, socket) do
      messages =
        Enum.reject(socket.assigns.messages, fn m ->
          Map.get(m, :waiting) == true or (Map.get(m, :mid_run) == true and m.text in texts)
        end)

      {:noreply,
       socket
       |> assign(messages: messages)
       |> push_event("restore-chat-input", %{text: Enum.join(texts, "\n\n")})}
    end

    def handle_info({:athena_done, _result}, %{assigns: %{streaming: false}} = socket),
      do: {:noreply, socket}

    def handle_info({:athena_done, result}, socket) do
      usage = result.usage || %{}

      status = %{
        iterations: result.iterations || 0,
        input_tokens: Map.get(usage, :input_tokens, 0),
        output_tokens: Map.get(usage, :output_tokens, 0),
        cost_usd: result.cost_usd || 0.0
      }

      ex_messages =
        case result.messages do
          [_ | _] = msgs -> msgs
          _ -> socket.assigns.ex_messages
        end

      new_tool_uis = Map.merge(socket.assigns.tool_uis, socket.assigns.stream_tool_ui)

      assistant_msg_id = socket.assigns.pending_assistant_msg_id || unique_id()

      assistant_msg = %{
        id: assistant_msg_id,
        role: :assistant,
        text: Sessions.final_message_text(socket.assigns.stream_text, result),
        tool_events: socket.assigns.stream_events,
        status: status,
        ex_snapshot: ex_messages
      }

      # The chat renders the details-stream items (tool calls, text segments)
      # whenever a turn has any — and ignores msg.text. An orchestrator that
      # delegates streams no prose, so its `finish` deliverable would only appear
      # as a collapsed tool row. Surface it as a final assistant-text item so the
      # answer shows in the chat.
      details_stream =
        socket.assigns.details_stream
        |> maybe_surface_deliverable(assistant_msg_id, socket.assigns.stream_text, result)
        |> stamp_added(socket.assigns.details_stream, run_time(socket, :now))

      # Upsert, not append: a reload mid-run may already have reopened this turn
      # as a placeholder, and two messages sharing an id is a duplicate DOM id.
      messages = upsert_message(socket.assigns.messages, assistant_msg)
      title = socket.assigns.session_title || derive_title(messages)

      socket =
        assign(socket,
          messages: messages,
          details_stream: details_stream,
          ex_messages: ex_messages,
          # Keep the latest provider session id for `resume:`; a result without
          # one (stateless provider) must not wipe resume state.
          provider_session_id: result.session_id || socket.assigns.provider_session_id,
          tool_uis: new_tool_uis,
          streaming: false,
          streaming_task_pid: nil,
          stream_text: "",
          stream_events: [],
          stream_tool_ui: %{},
          current_action: nil,
          awaiting_question: nil,
          pending_assistant_msg_id: nil,
          status: status,
          error: nil,
          session_title: title,
          orchestrator:
            terminal_orchestrator(
              socket.assigns.orchestrator_sid,
              Map.get(socket.assigns, :orchestrator),
              result
            )
        )

      socket =
        if socket.assigns.show_details and socket.assigns.details_tab == :git do
          assign(socket, git_diff: fetch_git_diff(socket.assigns.cwd))
        else
          socket
        end

      # Helpers' last journal lines land after the last autosave tick.
      socket =
        if socket.assigns.details_tab == :trace, do: load_trace_helpers(socket), else: socket

      {:noreply, save_session(socket)}
    end

    def handle_info({:athena_error, _reason}, %{assigns: %{streaming: false}} = socket),
      do: {:noreply, socket}

    def handle_info({:athena_error, reason}, socket) do
      {:noreply,
       assign(socket,
         streaming: false,
         streaming_task_pid: nil,
         current_action: nil,
         awaiting_question: nil,
         error: if(is_binary(reason), do: reason, else: inspect(reason))
       )}
    end

    # The run process went down. If we're still streaming, no {:athena_done,...}
    # or {:athena_error,...} arrived first — the run crashed (or was killed).
    # Reset the UI so the input is usable again. A `:normal`/`:killed` exit means
    # we already handled completion (or the user hit stop), so leave state alone.
    def handle_info(
          {:DOWN, _ref, :process, _pid, reason},
          %{assigns: %{streaming: true}} = socket
        )
        when reason not in [:normal, :killed] do
      {:noreply,
       assign(socket,
         streaming: false,
         streaming_task_pid: nil,
         current_action: nil,
         awaiting_question: nil,
         error: "run crashed: #{inspect(reason)}"
       )}
    end

    def handle_info({:DOWN, _ref, :process, _pid, _reason}, socket), do: {:noreply, socket}

    # ---------------------------------------------------------------------------
    # Template
    # ---------------------------------------------------------------------------

    @impl true
    def render(assigns) do
      assigns = assign(assigns, max_diff_lines: Tuning.get(:ui, :max_diff_lines, @max_diff_lines))

      ~H"""
      <%= if @page_loading do %>
        <div class="page-loading">
          <div class="page-loading-spinner"></div>
          <div class="page-loading-text">Connecting…</div>
        </div>
      <% else %>
      <div class="app">
        <%!-- Settings modal --%>
        <%= if @show_settings do %>
          <div class="modal-overlay" phx-window-keydown="cancel_settings" phx-key="Escape">
            <div class="modal modal--wide">
              <div class="modal-header">
                <span class="modal-title">Settings</span>
                <button type="button" class="modal-close" phx-click="cancel_settings">×</button>
              </div>
              <form phx-submit="save_settings">
                <div class="modal-body settings-body">
                  <p class="settings-intro">
                    Defaults were tuned against one local model. Change them per model —
                    applied immediately, and reloaded next start.
                  </p>

                  <%= for group <- ExAthena.Web.Settings.schema() do %>
                    <div class="settings-group">
                      <div class="settings-group-title">{group.title}</div>
                      <div :if={group.blurb} class="settings-group-blurb">{group.blurb}</div>

                      <%= for field <- group.fields do %>
                        <% id = {group.ns, field.key} %>
                        <% err = Map.get(@settings_errors, id) %>
                        <div class="settings-field">
                          <label class="field-label" for={"set-#{group.ns}-#{field.key}"}>
                            {field.label}
                            <span :if={ExAthena.Web.Settings.overridden?(id)} class="settings-badge">
                              changed
                            </span>
                          </label>
                          <%= if field.type == :select do %>
                            <select
                              id={"set-#{group.ns}-#{field.key}"}
                              class="field-input"
                              name={"#{group.ns}.#{field.key}"}
                            >
                              <option
                                :for={opt <- field.options}
                                value={opt}
                                selected={Map.get(@settings_values, id) == opt}
                              >
                                {opt}
                              </option>
                            </select>
                          <% else %>
                            <input
                              id={"set-#{group.ns}-#{field.key}"}
                              class={"field-input#{if err, do: " field-input--error", else: ""}"}
                              type="number"
                              name={"#{group.ns}.#{field.key}"}
                              value={Map.get(@settings_values, id)}
                              min={Map.get(field, :min, 0)}
                            />
                          <% end %>
                          <div class="field-hint">
                            <span :if={err} class="hint-err">{err}</span>
                            <span :if={is_nil(err)}>{field.help}</span>
                          </div>
                        </div>
                      <% end %>
                    </div>
                  <% end %>
                </div>
                <div class="modal-footer">
                  <button type="button" class="btn-secondary" phx-click="reset_settings">
                    Reset to defaults
                  </button>
                  <span :if={@settings_saved} class="hint-ok settings-saved">✓ Saved</span>
                  <button type="button" class="btn-secondary" phx-click="cancel_settings">Close</button>
                  <button type="submit" class="btn-primary">Save</button>
                </div>
              </form>
            </div>
          </div>
        <% end %>

        <%!-- New-session modal --%>
        <%= if @show_modal do %>
          <div class="modal-overlay" phx-window-keydown="cancel_modal" phx-key="Escape">
            <div class="modal">
              <div class="modal-header">
                <span class="modal-title">New session</span>
                <button type="button" class="modal-close" phx-click="cancel_modal">×</button>
              </div>
              <form phx-change="modal_path_change" phx-submit="create_session">
                <div class="modal-body">
                  <label class="field-label">Working directory</label>
                  <input
                    id="modal-path-input"
                    class={"field-input#{if @modal_path != "" and not @modal_path_valid, do: " field-input--error", else: ""}"}
                    type="text"
                    name="path"
                    value={@modal_path}
                    placeholder="/home/you/my-project  (Tab to complete)"
                    phx-hook="PathInput"
                  />
                  <div class="field-hint">
                    <%= cond do %>
                      <% @modal_path == "" -> %>
                        Enter a path, or press Tab to autocomplete.
                      <% @modal_path_valid -> %>
                        <span class="hint-ok">✓ Directory found</span>
                      <% true -> %>
                        <span class="hint-err">Directory not found</span>
                    <% end %>
                  </div>
                </div>
                <div class="modal-footer">
                  <button type="button" class="btn-secondary" phx-click="cancel_modal">Cancel</button>
                  <button
                    type="submit"
                    class={"btn-create#{if not @modal_path_valid, do: " btn-create--disabled", else: ""}"}
                    disabled={not @modal_path_valid}
                  >
                    Open →
                  </button>
                </div>
              </form>
            </div>
          </div>
        <% end %>

        <%!-- Sidebar --%>
        <aside class="sidebar">
          <div class="sidebar-logo">
            <div class="sidebar-logo-brand">
              <img class="sidebar-logo-img" src="/assets/exathena-logo.png" alt="ExAthena logo" />
              <span class="logo-text">ExAthena</span>
            </div>
            <button class="btn-plus" phx-click="show_modal" title="New session">+</button>
            <button class="btn-plus" phx-click="show_settings" title="Settings">⚙</button>
          </div>
          <div class="theme-row" id="theme-toggle" phx-hook="ThemeToggle">
            <span class="theme-icon">☀</span>
            <span class="theme-label">Light mode</span>
            <label class="theme-switch">
              <input type="checkbox" />
              <span class="theme-track"></span>
            </label>
          </div>

          <%!-- Active project --%>
          <%= if @cwd do %>
            <div class="cwd-bar">
              <span class="cwd-icon">⊡</span>
              <span class="cwd-name" title={@cwd}>{Path.basename(@cwd)}</span>
              <span class="cwd-path">{@cwd}</span>
            </div>
          <% end %>

          <div class="sidebar-section">
            <label class="field-label">Provider</label>
            <form phx-change="set_provider">
              <select class="field-select" name="value">
                <option :for={{label, val} <- @providers} value={val} selected={@provider == val}>
                  {label}
                </option>
              </select>
            </form>
          </div>

          <div class="sidebar-section">
            <label class="field-label" title="Concurrent requests this provider may serve. Local servers default to 1 — raise only after load-testing.">
              Parallel slots
            </label>
            <form phx-change="set_queue_slots">
              <input
                class="field-input"
                type="number"
                name="value"
                min="1"
                max="16"
                value={@queue_slots}
              />
            </form>
          </div>

          <div class="sidebar-section">
            <label class="field-label">
              Model
              <%= if @models_loading do %>
                <span class="field-loading-dot"></span>
              <% end %>
            </label>
            <%= if @models_loading do %>
              <div class="field-loading">fetching models…</div>
            <% else %>
              <%= if @available_models != [] do %>
                <%!-- Server-filtered model search we render ourselves, so full
                      model ids show (native <datalist> clips them to the input
                      width on Firefox/Safari) and substring search works on every
                      browser. When closed, the selection is shown as button TEXT
                      (not an <input value>): LiveView preserves user-edited input
                      values and won't reliably patch `value` after a change, so a
                      server-set value would leave the box looking empty. --%>
                <div class="model-search" phx-click-away="close_models">
                  <%= if @model_open do %>
                    <form phx-change="filter_models" phx-submit="set_model" autocomplete="off">
                      <input
                        class="field-input"
                        type="text"
                        name="value"
                        value={@model_query}
                        placeholder="search models…"
                        autocomplete="off"
                        phx-debounce="120"
                        phx-mounted={JS.focus()}
                      />
                    </form>
                    <% filtered = filter_models(@available_models, @model_query) %>
                    <div class="model-options">
                      <%!-- Use phx-value-model, NOT phx-value-value: a <button>
                            has a native `value` property (empty here) that takes
                            precedence over phx-value-value, so the server would
                            receive value="" and the selection would be lost.
                            onmousedown preventDefault keeps the input focused so
                            picking an option doesn't blur+re-render mid-click. --%>
                      <button
                        :for={m <- filtered}
                        type="button"
                        class={["model-option", m == @model && "model-option--selected"]}
                        onmousedown="event.preventDefault()"
                        phx-click="set_model"
                        phx-value-model={m}
                        title={m}
                      >
                        {m}
                      </button>
                      <div :if={filtered == []} class="model-option model-option--empty">
                        no match
                      </div>
                    </div>
                  <% else %>
                    <button
                      type="button"
                      class="field-input model-display"
                      phx-click="open_models"
                      title={@model}
                    >
                      <span class={[
                        "model-display-text",
                        @model in [nil, ""] && "model-display-text--empty"
                      ]}>
                        {(@model not in [nil, ""] && @model) || "search models…"}
                      </span>
                      <span class="model-display-caret">▾</span>
                    </button>
                  <% end %>
                </div>
              <% else %>
                <input
                  class="field-input"
                  type="text"
                  value={@model}
                  placeholder="model name"
                  phx-blur="set_model"
                  name="value"
                />
              <% end %>
            <% end %>
          </div>

          <div class="sidebar-section">
            <label class="field-label">What the chat may do</label>
            <form id="permission-form" phx-change="set_permission" phx-submit="set_permission">
              <select id="permission-select" class="field-select" name="value">
                <option
                  :for={{label, val} <- @permissions}
                  value={val}
                  selected={@permission == val}
                >
                  {label}
                </option>
              </select>
            </form>
            <div :if={@provider == "claude_code"} class="field-hint">
              Claude Code runs its own tools, so it cannot ask first: below Trusted it
              edits without asking.
            </div>
          </div>

          <div class="sidebar-section sidebar-actions">
            <button class="btn-secondary" phx-click="new_session">+ New session</button>
            <button class="btn-secondary" phx-click="toggle_sessions">
              {if @show_sessions, do: "▲ Sessions", else: "▼ Sessions"}
            </button>
          </div>

          <%!-- Session list --%>
          <%= if @show_sessions do %>
            <div class="session-list">
              <%= if @sessions == [] do %>
                <div class="session-empty">No saved sessions</div>
              <% else %>
                <div
                  :for={s <- @sessions}
                  class={"session-item#{if s.id == @session_id, do: " session-item--active", else: ""}"}
                >
                  <button class="session-load" phx-click="load_session" phx-value-id={s.id}>
                    <span class="session-title">{s.title || "Untitled"}</span>
                    <span class="session-meta">{s.provider} · {format_dt(s.updated_at)}</span>
                  </button>
                  <button class="session-delete" phx-click="delete_session" phx-value-id={s.id} title="Delete">×</button>
                </div>
              <% end %>
            </div>
          <% end %>

          <%!-- Recent projects --%>
          <%= if @recent_cwds != [] do %>
            <div class="sidebar-section">
              <label class="field-label">Recent</label>
              <div class="sidebar-recents">
                <div
                  :for={r <- @recent_cwds}
                  class={"sidebar-recent#{if r.cwd == @cwd, do: " sidebar-recent--active", else: ""}"}
                >
                  <button
                    class="sidebar-recent-btn"
                    phx-click="open_recent"
                    phx-value-cwd={r.cwd}
                    title={r.cwd}
                  >
                    <span class="sidebar-recent-name">{r.name}</span>
                    <span class="sidebar-recent-path">{r.cwd}</span>
                  </button>
                  <button
                    class="sidebar-recent-rm"
                    phx-click="remove_recent"
                    phx-value-cwd={r.cwd}
                    title="Remove"
                  >×</button>
                </div>
              </div>
            </div>
          <% end %>

          <%= if @status do %>
            <div class="status-block">
              <div class="status-row">
                <span class="status-key">iter</span>
                <span class="status-val">{@status.iterations}</span>
              </div>
              <div class="status-row">
                <span class="status-key">in</span>
                <span class="status-val">{@status.input_tokens} tok</span>
              </div>
              <div class="status-row">
                <span class="status-key">out</span>
                <span class="status-val">{@status.output_tokens} tok</span>
              </div>
              <div class="status-row">
                <span class="status-key">cost</span>
                <span class="status-val">${format_cost(@status.cost_usd)}</span>
              </div>
            </div>
          <% end %>
        </aside>

        <%!-- Main chat --%>
        <main class={"chat-main#{if @show_details, do: "", else: " chat-main--solo"}"} id="chat-main" phx-hook="SplitResize">
          <div class="panel-toggles">
            <button
              class={"btn-panel-toggle#{if @show_details, do: " btn-panel-toggle--active", else: ""}"}
              phx-click="toggle_details"
              title={if @show_details, do: "Hide changes", else: "Show changes"}
            >▤</button>
          </div>

          <div
            class="messages"
            id="messages"
            phx-hook="ScrollToBottom"
            data-streaming={to_string(@streaming)}
          >
            <%= if @messages == [] and not @streaming do %>
              <div class="empty-state">
                <div class="empty-icon">◈</div>
                <div class="empty-title">ExAthena</div>
                <%= if is_nil(@cwd) do %>
                  <div class="empty-sub">Open a project folder to start a session</div>
                  <%= if @recent_cwds != [] do %>
                    <div class="recent-projects">
                      <div class="recent-header">Recent projects</div>
                      <div :for={r <- @recent_cwds} class="recent-item">
                        <button class="recent-open" phx-click="open_recent" phx-value-cwd={r.cwd}>
                          <span class="recent-name">{r.name}</span>
                          <span class="recent-path">{r.cwd}</span>
                        </button>
                        <button class="recent-remove" phx-click="remove_recent" phx-value-cwd={r.cwd} title="Remove from list">×</button>
                      </div>
                    </div>
                  <% else %>
                    <div class="empty-hint">Click + to open a folder</div>
                  <% end %>
                <% else %>
                  <div class="empty-sub">
                    {@provider} · {Permission.label(Permission.parse(@permission))}
                  </div>
                <% end %>
              </div>
            <% end %>

            <.message
              :for={msg <- @messages}
              msg={msg}
              details_stream={@details_stream}
              chat_expanded={@chat_expanded}
              file_links={@file_links}
            />

            <%= if @streaming do %>
              <.streaming_message
                details_stream={@details_stream}
                msg_id={@pending_assistant_msg_id}
                current_action={@current_action}
                worker_action={active_worker_action(@orchestrator)}
                chat_expanded={@chat_expanded}
                file_links={@file_links}
              />
            <% end %>

            <%= if assigns[:notice] do %>
              <div class="msg-error" data-role="notice">{@notice}</div>
            <% end %>
            <%= if @error do %>
              <div class="msg-error">⚠ {@error}</div>
            <% end %>
          </div>

          <%!-- Mount point for the jump-to-latest pill, owned entirely by the
                ScrollToBottom hook. It must live OUTSIDE the scroll container
                (an absolutely positioned child of a scroller scrolls with the
                content) and be ignored by the server, or the next streamed
                token's diff would delete the pill the hook just built. --%>
          <div class="jump-slot" id="messages-jump" phx-update="ignore"></div>

          <%= if @show_details do %>
            <div class="chat-divider" id="chat-divider" aria-label="Resize panes" role="separator"></div>

            <div class="details-pane">
              <div class="details-tabs">
                <button
                  class={tab_class(@details_tab, :overview)}
                  phx-click="switch_details_tab"
                  phx-value-tab="overview"
                >Overview</button>
                <button
                  class={tab_class(@details_tab, :log)}
                  phx-click="switch_details_tab"
                  phx-value-tab="log"
                >Log</button>
                <button
                  class={tab_class(@details_tab, :trace)}
                  phx-click="switch_details_tab"
                  phx-value-tab="trace"
                  id="details-tab-trace"
                >Trace</button>
                <button
                  class={tab_class(@details_tab, :git)}
                  phx-click="switch_details_tab"
                  phx-value-tab="git"
                >Git</button>
                <button
                  class={tab_class(@details_tab, :terminal)}
                  phx-click="switch_details_tab"
                  phx-value-tab="terminal"
                >Terminal</button>
                <button
                  class={tab_class(@details_tab, :files)}
                  phx-click="switch_details_tab"
                  phx-value-tab="files"
                >Files</button>
                <span class="details-tabs-spacer"></span>
                <%= if @details_tab == :git do %>
                  <button class="details-tab-action" phx-click="refresh_git_diff" title="Refresh">↺</button>
                <% end %>
                <%= if @details_tab == :terminal do %>
                  <button class="details-tab-action" phx-click="term_new" title="New terminal">+</button>
                  <button
                    :if={@terminals != []}
                    class="details-tab-action"
                    phx-click="term_stop_all"
                    title="Stop all terminals"
                  >⏻ all</button>
                <% end %>
              </div>

              <%= case @details_tab do %>
                <% :overview -> %>
                  <div class="details-tab-body">
                    <%= if @orchestrator do %>
                      <.overview_panel
                        orchestrator={@orchestrator}
                        gpu={@gpu_stats}
                        focus={@overview_focus}
                        expanded={@ov_expanded}
                      />
                    <% else %>
                      <div class="details-empty">
                        <div class="details-empty-title">Overview</div>
                        <div class="details-empty-sub">
                          Send a message to watch the run live: agents, todos, conclusions, and GPU queue.
                        </div>
                      </div>
                    <% end %>
                  </div>
                <% :trace -> %>
                  <div class="details-tab-body details-tab-body--trace">
                    <%!-- The kept drawing, passed as itself so a streamed token
                          redraws nothing; a fresh build only when it belongs to
                          another session (a new or forked chat). --%>
                    <%= if @trace && @trace.id == @session_id do %>
                      <TraceComponents.trace_panel trace={@trace} selected={@trace_selected} />
                    <% else %>
                      <TraceComponents.trace_panel
                        trace={
                          Trace.build(
                            %{
                              id: @session_id,
                              title: @session_title,
                              cwd: @cwd,
                              created_at: @session_created_at,
                              details_stream: @details_stream
                            },
                            @trace_helpers
                          )
                        }
                        selected={@trace_selected}
                      />
                    <% end %>
                  </div>
                <% :git -> %>
                  <div class="details-tab-body details-tab-body--git">
                    <%= cond do %>
                      <% is_nil(@git_diff) -> %>
                        <div class="diff-panel-empty">Not a git repository or git not available.</div>
                      <% @git_diff == [] -> %>
                        <div class="diff-panel-empty">Working tree clean — no changes.</div>
                      <% true -> %>
                        <div class="git-diff-output">
                          <%= for {kind, line} <- @git_diff do %>
                            <div class={"gdiff-line gdiff-#{kind}"}>{line}</div>
                          <% end %>
                        </div>
                    <% end %>
                  </div>
                <% :terminal -> %>
                  <%!-- Body rendered by the persistent panel below (kept
                        mounted across tab switches so xterm state survives). --%>
                <% :files -> %>
                  <div class="details-tab-body">
                    <.files_panel
                      cwd={@cwd}
                      files={@files}
                      file_links={@file_links}
                    />
                  </div>
                <% _ -> %>
                  <div
                    class="details-tab-body"
                    id="details-pane"
                    phx-hook="ScrollToBottom"
                    data-streaming={to_string(@streaming)}
                  >
                    <.details_pane stream={@details_stream} max_diff_lines={Tuning.get(:ui, :max_diff_lines, @max_diff_lines)} />
                  </div>
                  <div class="jump-slot" id="details-pane-jump" phx-update="ignore"></div>
              <% end %>

              <%!-- ALWAYS mounted (hidden unless the Terminal tab is active):
                    switching right-pane tabs must not destroy the xterm hooks,
                    or remounting replays the PTY's device-queries and xterm
                    re-answers them as shell commands. --%>
              <.terminal_panel
                terminals={@terminals}
                active={@active_terminal}
                visible={@details_tab == :terminal}
              />
            </div>
          <% end %>

          <div class="input-bar" id="image-input-bar" phx-hook="ImageInput">
            <%= if @awaiting_question do %>
              <div class="ask-user">
                <div class="ask-user-head">
                  <span class="ask-user-icon">?</span>
                  <span class="ask-user-label">ExAthena is asking</span>
                </div>
                <div class="ask-user-question">{@awaiting_question.question}</div>
                <%= if @awaiting_question.options not in [nil, []] do %>
                  <div class="ask-user-options">
                    <button
                      :for={opt <- @awaiting_question.options}
                      type="button"
                      class="ask-user-option"
                      phx-click="answer_option"
                      phx-value-option={opt}
                    >{opt}</button>
                  </div>
                <% end %>
              </div>
            <% end %>
            <%= if @pending_images != [] do %>
              <div class="img-preview-bar">
                <div
                  :for={{img, idx} <- Enum.with_index(@pending_images)}
                  class="img-preview-item"
                >
                  <img
                    src={"data:#{img.media_type};base64,#{img.data}"}
                    class="img-preview-thumb"
                    alt="attached image"
                  />
                  <button
                    type="button"
                    class="img-preview-remove"
                    phx-click="remove_image"
                    phx-value-index={idx}
                    title="Remove image"
                  >×</button>
                </div>
              </div>
            <% end %>
            <form class="input-form" phx-submit="send">
              <label
                class={"btn-attach#{if @streaming or is_nil(@cwd), do: " btn-attach--disabled", else: ""}"}
                for="image-file-input"
                title="Attach image (or paste / drop)"
              >⊕</label>
              <input type="file" id="image-file-input" accept="image/*" multiple />
              <textarea
                id="chat-input"
                class="input-textarea"
                name="text"
                placeholder={input_placeholder(@cwd, @awaiting_question)}
                disabled={is_nil(@cwd)}
                phx-hook="SubmitOnEnter"
              ></textarea>
              <button
                class={if @streaming, do: "btn-stop", else: "btn-send#{if is_nil(@cwd), do: " btn-send--disabled", else: ""}"}
                type={if @streaming, do: "button", else: "submit"}
                phx-click={if @streaming, do: "stop"}
                disabled={not @streaming and is_nil(@cwd)}
              >
                <%= if @streaming do %>
                  ■
                <% else %>
                  ↑
                <% end %>
              </button>
            </form>
          </div>
        </main>
      </div>
      <% end %>
      """
    end

    # ---------------------------------------------------------------------------
    # Sub-components
    # ---------------------------------------------------------------------------

    defp tab_class(active, tab),
      do: "details-tab" <> if(active == tab, do: " details-tab--active", else: "")

    # ── Terminal tab ───────────────────────────────────────────────────

    defp open_terminal(socket) do
      id = "term-" <> (:crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false))
      cwd = socket.assigns.cwd || System.user_home!() || "/"
      n = length(socket.assigns.terminals) + 1

      case ExAthena.Terminal.Server.start_for(id: id, owner: self(), cwd: cwd) do
        {:ok, _pid} ->
          terminals =
            socket.assigns.terminals ++ [%{id: id, title: "shell #{n}", status: :running}]

          assign(socket, terminals: terminals, active_terminal: id)

        {:error, _reason} ->
          socket
      end
    end

    defp close_terminal(socket, id) do
      ExAthena.Terminal.Server.stop(id)
      terminals = Enum.reject(socket.assigns.terminals, &(&1.id == id))

      active =
        if socket.assigns.active_terminal == id do
          case terminals do
            [first | _] -> first.id
            [] -> nil
          end
        else
          socket.assigns.active_terminal
        end

      assign(socket, terminals: terminals, active_terminal: active)
    end

    attr :terminals, :list, required: true
    attr :active, :string, default: nil
    attr :visible, :boolean, default: true

    defp terminal_panel(assigns) do
      ~H"""
      <div class={["details-tab-body term-panel", not @visible && "is-hidden"]}>
        <%= if @terminals == [] do %>
          <div class="details-empty">
            <div class="details-empty-title">Terminal</div>
            <div class="details-empty-sub">No terminals. Click + to open a shell.</div>
          </div>
        <% else %>
          <div class="term-subtabs">
            <button
              :for={t <- @terminals}
              class={["term-subtab", t.id == @active && "term-subtab--active"]}
              phx-click="term_select"
              phx-value-id={t.id}
            >
              <span class={["term-dot", "term-dot--#{t.status}"]}></span>
              {t.title}
              <span class="term-subtab-close" phx-click="term_stop" phx-value-id={t.id} title="Stop">×</span>
            </button>
          </div>

          <%!-- One xterm.js instance per terminal. The hook owns its DOM
                (phx-update="ignore"); inactive ones are hidden (not removed)
                so their xterm + scrollback survive tab switches. --%>
          <div class="term-screens">
            <div
              :for={t <- @terminals}
              class={["term-xterm-wrap", t.id == @active && "is-active"]}
            >
              <div
                id={"xterm-#{t.id}"}
                class="term-xterm"
                phx-hook="Terminal"
                phx-update="ignore"
                data-term-id={t.id}
              >
              </div>
            </div>
          </div>
        <% end %>
      </div>
      """
    end

    # ── Files tab ──────────────────────────────────────────────────────

    # List the open folder's root once and expand it so the top level shows.
    defp files_list_root(socket) do
      cwd = socket.assigns.cwd
      files = socket.assigns.files

      case ExAthena.Web.Files.list_dir(cwd, cwd) do
        {:ok, entries} ->
          assign(socket,
            files: %{
              files
              | root: cwd,
                tree: Map.put(files.tree, cwd, entries),
                expanded: MapSet.put(files.expanded, cwd),
                error: nil
            }
          )

        {:error, reason} ->
          assign(socket, files: %{files | root: cwd, error: reason})
      end
    end

    defp files_error_text(:no_root), do: "Open a project folder first."
    defp files_error_text(:outside_root), do: "That path is outside the open folder."
    defp files_error_text(:no_such_directory), do: "Directory not found."
    defp files_error_text(:not_a_directory), do: "Not a directory."
    defp files_error_text(:no_such_file), do: "File not found."
    defp files_error_text(:not_a_file), do: "Not a file."
    defp files_error_text(reason), do: "Could not read that: #{inspect(reason)}."

    defp files_size(n) when n < 1024, do: "#{n} B"
    defp files_size(n) when n < 1_048_576, do: "#{Float.round(n / 1024, 1)} KB"
    defp files_size(n), do: "#{Float.round(n / 1_048_576, 2)} MB"

    defp files_panel(assigns) do
      ~H"""
      <div class="files-panel">
        <%= if is_nil(@cwd) do %>
          <div class="details-empty">
            <div class="details-empty-title">Files</div>
            <div class="details-empty-sub">Open a project folder first to browse its files.</div>
          </div>
        <% else %>
          <div class="files-toolbar">
            <span class="files-path">{Path.basename(@cwd)}</span>
            <%= if @files.content != nil do %>
              <span class="files-path files-path--selected">{Path.relative_to(@files.content.path, @cwd)}</span>
            <% end %>
            <button class="files-nav-btn files-toolbar-collapse" phx-click="files_collapse_all" title="Collapse all directories">
              collapse all
            </button>
          </div>

          <%= if @files.error != nil do %>
            <div class="files-error">{files_error_text(@files.error)}</div>
          <% end %>

          <div class="files-tree">
            <.files_tree_level
              dir={@cwd}
              depth={0}
              files={@files}
            />
          </div>

          <%= if @files.content != nil do %>
            <div class="files-view">
              <div class="file-header files-view-header">
                <span class="files-view-name">{Path.basename(@files.content.path)}</span>
                <span class="files-view-size">{files_size(@files.content.size)}</span>
                <button
                  :if={FileLinks.previewable?(@files.content.path)}
                  class={["files-nav-btn files-view-preview", @files.preview && "files-nav-btn--on"]}
                  phx-click="files_toggle_preview"
                  title="Render this file as a page, sandboxed"
                >
                  preview
                </button>
                <%!-- A plain <a>, not a phx-click: the bytes come from
                      /files/download over HTTP, never over the websocket. --%>
                <a
                  :if={@file_links}
                  class="files-nav-btn files-view-download"
                  href={FileLinks.download_url(@file_links.token, @files.content.path)}
                  title="Download this file"
                >
                  ↓
                </a>
                <button class="files-nav-btn files-view-close" phx-click="files_close" title="Close file">×</button>
              </div>
              <%!-- The preview renders model-authored HTML, so the iframe is
                    sandboxed WITHOUT allow-same-origin: scripts may run, but in
                    an opaque origin with no cookies, no storage and no access to
                    this document. The response repeats it as a CSP header — see
                    ExAthena.Web.FileController. --%>
              <%= cond do %>
                <% @files.preview and @file_links != nil -> %>
                  <iframe
                    class="files-preview"
                    src={FileLinks.preview_url(@file_links.token, @files.content.path)}
                    sandbox="allow-scripts"
                    referrerpolicy="no-referrer"
                    title={"Sandboxed preview of " <> Path.basename(@files.content.path)}
                  >
                  </iframe>
                  <div class="files-notice">sandboxed preview — no access to this session</div>
                <% @files.content.binary -> %>
                  <div class="files-notice">binary file — content not shown</div>
                <% true -> %>
                  <pre class="file-content files-view-content">{@files.content.content}</pre>
                  <%= if @files.content.truncated do %>
                    <div class="files-notice">showing first 2 MB of {files_size(@files.content.size)}</div>
                  <% end %>
              <% end %>
            </div>
          <% end %>
        <% end %>
      </div>
      """
    end

    # One level of the tree: the entries of `dir` (already listed, per the
    # lazy-load contract) plus the children of every expanded subdirectory.
    # Indented per depth (inline style so the CSS worker can restyle freely).
    defp files_tree_level(assigns) do
      assigns = assign(assigns, :entries, Map.get(assigns.files.tree, assigns.dir) || [])

      ~H"""
      <div class="files-tree-level" style={"--files-depth: #{@depth}; padding-left: calc(#{@depth} * 0.9rem);"}>
        <.files_tree_row
          :for={e <- @entries}
          e={e}
          depth={@depth}
          files={@files}
        />
      </div>
      """
    end

    defp files_tree_row(assigns) do
      assigns = assign(assigns, :expanded, MapSet.member?(assigns.files.expanded, assigns.e.path))

      ~H"""
      <%= if @e.is_dir do %>
        <div class="files-tree-dir">
          <button
            class={["files-row files-row--dir", @expanded && "files-row--expanded"]}
            phx-click="files_toggle"
            phx-value-path={@e.path}
            title={@e.path}
            aria-expanded={@expanded}
          >
            <span class="files-toggle">{if(@expanded, do: "▾", else: "▸")}</span>
            <span class="files-row-name">{@e.name}</span>
          </button>
          <div :if={@expanded} class="files-tree-children">
            <.files_tree_level dir={@e.path} depth={@depth + 1} files={@files} />
          </div>
        </div>
      <% else %>
        <button
          class={["files-row files-tree-file", @e.path == @files.selected && "files-row--active"]}
          phx-click="files_open"
          phx-value-path={@e.path}
          title={@e.path}
        >
          <span class="files-row-glyph">·</span>
          <span class="files-row-name">{@e.name}</span>
        </button>
      <% end %>
      """
    end

    defp input_placeholder(nil, _), do: "Open a project folder first (+ button)"
    defp input_placeholder(_cwd, q) when not is_nil(q), do: "Type your answer… (Enter to send)"

    defp input_placeholder(_cwd, _),
      do: "Message ExAthena… (Enter to send, Shift+Enter for newline)"

    defp message(%{msg: %{role: :user}} = assigns) do
      assigns = assign(assigns, :msg_images, Map.get(assigns.msg, :images, []))

      ~H"""
      <div class={["msg msg--user", Map.get(@msg, :waiting) && "msg--waiting"]}>
        <div class="msg-role">
          you
          <span :if={Map.get(@msg, :waiting)} class="msg-waiting">
            waiting for the chat to finish its step
          </span>
        </div>
        <%= if @msg_images != [] do %>
          <div class="msg-images">
            <img :for={src <- @msg_images} src={src} class="msg-image" alt="attached image" />
          </div>
        <% end %>
        <%= if @msg.text != "" do %>
          <div class="msg-body">{@msg.text}</div>
        <% end %>
      </div>
      """
    end

    defp message(%{msg: %{role: :assistant}} = assigns) do
      assigns = assign(assigns, :items, message_items(assigns.details_stream, assigns.msg.id))

      ~H"""
      <div class="msg msg--assistant">
        <div class="msg-role">
          assistant
          <button class="btn-fork" phx-click="fork_at" phx-value-msg_id={@msg.id} title="Fork conversation from here">
            ⑂ fork
          </button>
          <button
            class="btn-fork"
            phx-click="rewind_to"
            phx-value-msg_id={@msg.id}
            data-role="rewind"
            title="Go back to here and put back the files changed after it"
            data-confirm="Go back to this reply? Later messages leave the chat, and files they changed go back as they were, where ExAthena kept a copy."
          >
            ↶ rewind
          </button>
        </div>
        <%= if @items == [] do %>
          <div class="msg-body md" id={"md-#{@msg.id}"}>{Markdown.render(@msg.text, links: @file_links)}</div>
        <% else %>
          <.assistant_item
            :for={item <- @items}
            item={item}
            streaming={false}
            live={false}
            chat_expanded={@chat_expanded}
            file_links={@file_links}
          />
        <% end %>
        <%= if @msg.status do %>
          <div class="msg-footer">
            iter={@msg.status.iterations} · {@msg.status.input_tokens}/{@msg.status.output_tokens} tok · ${format_cost(@msg.status.cost_usd)}
          </div>
        <% end %>
      </div>
      """
    end

    defp streaming_message(assigns) do
      items = message_items(assigns.details_stream, assigns.msg_id)

      assigns =
        assigns
        |> assign(:items, items)
        |> assign(:last_idx, length(items) - 1)

      ~H"""
      <div class="msg msg--assistant msg--streaming">
        <div class="msg-role">
          assistant
          <span class="thinking-dot">●</span>
          <%= if @current_action do %>
            <span class="current-action">
              <span class="action-icon">⚡</span> {@current_action}
            </span>
          <% end %>
          <%!-- While a worker runs, the orchestrator's own action is just
                "running spawn_agent…"; this says what the worker is doing. --%>
          <span :if={@worker_action} class="worker-action">↳ {@worker_action}</span>
        </div>
        <.assistant_item
          :for={{item, idx} <- Enum.with_index(@items)}
          item={item}
          streaming={true}
          live={idx == @last_idx}
          chat_expanded={@chat_expanded}
          file_links={@file_links}
        />
        <div class="msg-body" style="white-space: pre-wrap"><span class="cursor">▋</span></div>
      </div>
      """
    end

    # Reasoning content: streams in an OPEN block while it is the newest entry
    # of the in-progress turn, then auto-collapses once the model moves on.
    # Expansion afterwards is SERVER-owned (chat_expanded) — streaming
    # re-renders would strip a user-toggled native <details open>.
    defp assistant_item(%{item: {:thinking, e}} = assigns) do
      key = "think:#{e.id}"

      assigns =
        assigns
        |> assign(:e, e)
        |> assign(:key, key)
        |> assign(:open?, assigns.live or MapSet.member?(assigns.chat_expanded, key))

      ~H"""
      <div class="msg-thinking">
        <button class="msg-thinking-summary" phx-click="chat_toggle" phx-value-key={@key}>
          {if @open?, do: "▾", else: "▸"} thinking<span :if={@live} class="msg-thinking-live">…</span>
        </button>
        <div :if={@open?} class="msg-thinking-body">{@e.payload.text}</div>
      </div>
      """
    end

    # Render a single inline item of an assistant turn (text segment, tool call,
    # or subagent activity) at its actual chronological position. Streaming text
    # is shown raw (no markdown re-render churn); finalized text is markdown.
    defp assistant_item(%{item: {:text, e}, streaming: true} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="msg-body" style="white-space: pre-wrap">{@e.payload.text}</div>
      """
    end

    defp assistant_item(%{item: {:text, e}} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="msg-body md" id={"md-#{@e.id}"}>{Markdown.render(@e.payload.text, links: @file_links)}</div>
      """
    end

    defp assistant_item(%{item: {:tool, call, result}} = assigns) do
      assigns = assign(assigns, call: call, result: result)

      ~H"""
      <div class="tool-events tool-events--compact">
        <button
          type="button"
          class="tool-one-liner"
          phx-click="focus_detail"
          phx-value-id={@call.payload.tool_call_id}
          title="Show details on the right"
        >
          <span class="tool-arrow">→</span>
          <span class="tool-name">{@call.payload.name}</span>
          <span class="tool-args">{preview_args(@call.payload.arguments)}</span>
          <%= if @result do %>
            <span class={"tool-result-inline#{if @result.payload.is_error, do: " tool-result-inline--error", else: ""}"}>
              <span class="tool-arrow">{if @result.payload.is_error, do: "✗", else: "←"}</span>
              <span class="tool-result-content">{summarize(@result.payload.content)}</span>
            </span>
          <% end %>
        </button>
      </div>
      """
    end

    defp assistant_item(%{item: {:subagent, spawn, result}} = assigns) do
      assigns = assign(assigns, spawn: spawn, result: result)

      ~H"""
      <div class="tool-events tool-events--compact">
        <button
          type="button"
          class="tool-one-liner"
          phx-click="focus_detail"
          phx-value-id={Map.get(@spawn.payload, :id)}
          title="Show details on the right"
        >
          <span class="tool-arrow">⊕</span>
          <span class="tool-name">subagent</span>
          <span class="tool-args">{summarize(Map.get(@spawn.payload, :prompt, ""))}</span>
          <%= if @result do %>
            <span class="tool-result-inline">
              <span class="tool-arrow">←</span>
              <span class="tool-result-content">{Map.get(@result.payload, :len, 0)} chars</span>
            </span>
          <% end %>
        </button>
      </div>
      """
    end

    defp assistant_item(assigns), do: ~H""

    defp tool_ui_panel(%{ui: %{kind: :diff}} = assigns) do
      ~H"""
      <div class="ui-panel ui-panel--diff">
        <div class="diff-header">
          <span class="diff-path">{@ui.path}</span>
          <span class="diff-stats">{@ui.changed_lines} changed / {@ui.total_lines} lines</span>
        </div>
        <div class="diff-body">
          <%= for {kind, line} <- @ui.lines do %>
            <%= if kind == :gap do %>
              <div class="diff-gap">{line}</div>
            <% else %>
              <div class={"diff-line diff-#{kind}"}>
                <span class="diff-mark">{diff_mark(kind)}</span>
                <span class="diff-text">{line}</span>
              </div>
            <% end %>
          <% end %>
          <%= if @ui.truncated do %>
            <div class="diff-truncated">… showing first {@ui.shown} lines</div>
          <% end %>
        </div>
      </div>
      """
    end

    defp tool_ui_panel(%{ui: %{kind: :process}} = assigns) do
      ~H"""
      <div class="ui-panel ui-panel--process">
        <div class="process-header">
          <span class="process-cmd">{@ui.command}</span>
          <span class={"process-exit#{if @ui.exit_code != 0, do: " process-exit--error", else: ""}"}> exit {@ui.exit_code}</span>
          <span class="process-time">{@ui.duration_ms}ms</span>
        </div>
        <pre class="process-output">{@ui.stdout}</pre>
      </div>
      """
    end

    defp tool_ui_panel(%{ui: %{kind: :file}} = assigns) do
      ~H"""
      <div class="ui-panel ui-panel--file">
        <div class="file-header">{@ui.path}</div>
        <pre class="file-content">{@ui.content}</pre>
      </div>
      """
    end

    defp tool_ui_panel(assigns), do: ~H""

    # ---------------------------------------------------------------------------
    # Right-pane: details_stream renderer
    # ---------------------------------------------------------------------------

    defp details_pane(%{stream: []} = assigns) do
      ~H"""
      <div class="details-empty">
        <div class="details-empty-title">Activity</div>
        <div class="details-empty-sub">Tool calls, results, and thinking will stream here.</div>
      </div>
      """
    end

    defp details_pane(assigns) do
      assigns = assign(assigns, :entries, Enum.reverse(assigns.stream))

      ~H"""
      <div class="details-list" id="details-list">
        <.detail_entry :for={e <- @entries} entry={e} />
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :user_text} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--user" id={"detail-#{@e.id}"}>
        <div class="detail-label">you</div>
        <div class="detail-text">{@e.payload.text}</div>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :assistant_text} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--assistant" id={"detail-#{@e.id}"}>
        <div class="detail-label">assistant</div>
        <div class="detail-text" style="white-space: pre-wrap">{@e.payload.text}</div>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :thinking} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--thinking" id={"detail-#{@e.id}"}>
        <div class="detail-label">thinking</div>
        <div class="detail-text" style="white-space: pre-wrap">{@e.payload.text}</div>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :tool_call} = e} = assigns) do
      assigns =
        assign(assigns,
          e: e,
          args_pretty: format_args(e.payload.arguments)
        )

      ~H"""
      <div
        class="detail-entry detail-entry--tool-call"
        id={"detail-#{@e.id}"}
        data-tool-call-id={@e.payload.tool_call_id}
      >
        <div class="detail-label">
          <span class="tool-arrow">→</span> {@e.payload.name}
        </div>
        <pre class="detail-pre">{@args_pretty}</pre>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :tool_result} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div
        class={"detail-entry detail-entry--tool-result#{if @e.payload.is_error, do: " detail-entry--error", else: ""}"}
        id={"detail-#{@e.id}"}
        data-tool-call-id={@e.payload.tool_call_id}
      >
        <div class="detail-label">
          <span class="tool-arrow">{if @e.payload.is_error, do: "✗", else: "←"}</span>
          {if @e.payload.is_error, do: "error", else: "result"}
        </div>
        <pre class="detail-pre">{@e.payload.content}</pre>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :tool_ui} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div
        class="detail-entry detail-entry--tool-ui"
        id={"detail-#{@e.id}"}
        data-tool-call-id={@e.payload.tool_call_id}
      >
        <.tool_ui_panel ui={@e.payload.ui} />
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :iteration} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--iteration" id={"detail-#{@e.id}"}>
        <span class="detail-divider-line"></span>
        <span class="detail-divider-label">iteration {@e.payload.n}</span>
        <span class="detail-divider-line"></span>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :compaction} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--meta" id={"detail-#{@e.id}"}>
        <div class="detail-label">compaction</div>
        <div class="detail-text">
          {Map.get(@e.payload, :before)} → {Map.get(@e.payload, :after)} tokens
          <%= if reason = Map.get(@e.payload, :reason) do %>
            · {inspect(reason)}
          <% end %>
        </div>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :subagent_spawn} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--subagent" id={"detail-#{@e.id}"}>
        <div class="detail-label">subagent spawn · {inspect(Map.get(@e.payload, :id))}</div>
        <pre class="detail-pre">{Map.get(@e.payload, :prompt, "")}</pre>
      </div>
      """
    end

    # The spawn_agent call this boundary event pairs with already rendered its
    # report in full, above, as an ordinary :tool_result — with the runtime
    # footer (worker id, quota remaining) this event never carries. Drawing
    # both showed every worker's report twice, back to back, in the Activity
    # log (issue #264). apply_event/2 already reduced this entry's payload to
    # an id and a length, so there is nothing left here worth a second block.
    defp detail_entry(%{entry: %{type: :subagent_result}} = assigns), do: ~H""

    defp detail_entry(%{entry: %{type: :structured_retry} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--meta" id={"detail-#{@e.id}"}>
        <div class="detail-label">structured-retry attempt {Map.get(@e.payload, :attempt)}</div>
        <pre class="detail-pre">{inspect(Map.get(@e.payload, :error))}</pre>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :usage} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--meta" id={"detail-#{@e.id}"}>
        <div class="detail-label">usage</div>
        <pre class="detail-pre">{inspect(Map.get(@e.payload, :usage))}</pre>
      </div>
      """
    end

    # What the runtime told the model (issue 351). These notes never enter the
    # transcript, so this row is the only place a person sees them.
    defp detail_entry(%{entry: %{type: :steer} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--meta" id={"detail-#{@e.id}"}>
        <div class="detail-label">note to model · {steer_label(@e.payload)}</div>
        <pre class="detail-pre">{Map.get(@e.payload, :text)}</pre>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :error} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--error" id={"detail-#{@e.id}"}>
        <div class="detail-label">⚠ error</div>
        <div class="detail-text">{Map.get(@e.payload, :reason)}</div>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :ask_user} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--ask-user" id={"detail-#{@e.id}"}>
        <div class="detail-label">? asked the user</div>
        <div class="detail-text">{@e.payload.question}</div>
      </div>
      """
    end

    defp detail_entry(%{entry: %{type: :ask_user_answer} = e} = assigns) do
      assigns = assign(assigns, :e, e)

      ~H"""
      <div class="detail-entry detail-entry--ask-user-answer" id={"detail-#{@e.id}"}>
        <div class="detail-label">↳ user answered</div>
        <div class="detail-text">{@e.payload.answer}</div>
      </div>
      """
    end

    defp detail_entry(assigns), do: ~H""

    defp steer_label(%{kind: :finish_check, check: check}), do: "#{check} check"
    defp steer_label(%{kind: kind}), do: kind |> to_string() |> String.replace("_", " ")
    defp steer_label(_payload), do: "note"

    # ---------------------------------------------------------------------------
    # Overview tab — live orchestration state
    # ---------------------------------------------------------------------------

    defp overview_panel(assigns) do
      assigns =
        assigns
        |> assign(:focused, find_agent(assigns.orchestrator, assigns.focus))
        # parent_id → [child agents], for rendering the nested agent tree.
        |> assign(:by_parent, Enum.group_by(assigns.orchestrator.agents, & &1.parent_id))
        |> assign(:tokens, token_summary(assigns.orchestrator))

      ~H"""
      <div class="ov-panel">
        <%= if @tokens && @tokens.agent_count > 0 do %>
          <div class="ov-tokens">
            orchestrator {fmt_tokens(@tokens.orchestrator)} · {@tokens.agent_count} agents {fmt_tokens(
              @tokens.workers
            )}
          </div>
        <% end %>
        <%= if @focus do %>
          <.agent_focus info={@focused} focus_id={@focus} />
        <% else %>
          <%= if @orchestrator.main.todos == [] and @orchestrator.agents == [] do %>
            <div class="details-empty">
              <div class="details-empty-sub">No tasks yet — the agent tree will appear here.</div>
            </div>
          <% end %>

          <%!-- The whole Overview is the task → agent tree: each todo, the agents
                working on it, and the sub-agents they spawn (recursively). --%>
          <.task_node
            :for={node <- task_nodes(@orchestrator)}
            todo={node.todo}
            agents={node.agents}
            by_parent={@by_parent}
          />

          <%= if (orphans = orphan_agents(@orchestrator)) != [] do %>
            <div class="ov-focus-label ov-tree-label">other agents</div>
            <.agent_tree_node :for={agent <- orphans} agent={agent} by_parent={@by_parent} />
          <% end %>
        <% end %>
      </div>
      """
    end

    # ── Task tree: one collapsible node per orchestrator todo ─────────

    # Join main todos with the TOP-LEVEL worker agents linked to them (by todo
    # content — the linkage SpawnAgent records). Nested sub-agents (parent_id is
    # another worker, not :main) render under their parent in the tree, not here.
    defp task_nodes(%{main: main, agents: agents}) do
      top = Enum.filter(agents, &(&1.parent_id == :main))

      Enum.map(main.todos, fn todo ->
        %{todo: todo, agents: Enum.filter(top, &(&1.linked_todo == todo.content))}
      end)
    end

    # Top-level workers not linked to any todo get their own subtree below the
    # task list. (Nested agents are NOT orphans — they hang off their parent.)
    @doc false
    def orphan_agents(%{main: main, agents: agents}) do
      todo_contents = MapSet.new(main.todos, & &1.content)

      Enum.filter(agents, fn a ->
        a.parent_id == :main and !(a.linked_todo && MapSet.member?(todo_contents, a.linked_todo))
      end)
    end

    # One task = an orchestrator todo. Always-expanded: its content + status,
    # then the agents working on it (recursively, via agent_tree_node).
    defp task_node(assigns) do
      ~H"""
      <div class={["ov-task", "ov-task--#{@todo.status}", "ov-task--open"]}>
        <div class="ov-task-head">
          <span class="ov-todo-marker">{todo_marker(@todo.status)}</span>
          <span class="ov-task-title">{@todo.content}</span>
          <span :if={@agents != []} class={["ov-badge", "ov-badge--#{hd(Enum.reverse(@agents)).status}"]}>
            {badge_label(hd(Enum.reverse(@agents)).status)}
          </span>
        </div>

        <div class="ov-task-body">
          <div :if={@agents == []} class="ov-task-summary ov-conclusion--derived">
            not started — no worker assigned yet
          </div>
          <.agent_tree_node :for={agent <- @agents} agent={agent} by_parent={@by_parent} />
        </div>
      </div>
      """
    end

    # Recursive tree node: one agent — its name (click → full details), status,
    # and what it's doing right now — with any sub-agents IT spawned nested and
    # indented below. Deliberately minimal: no result/sub-todo detail here, that
    # lives in the click-through agent_focus view.
    @doc false
    def agent_tree_node(assigns) do
      assigns =
        assigns
        |> assign(:children, Map.get(assigns.by_parent, assigns.agent.id, []))
        |> assign(:live_text, AgentInfo.live_text(assigns.agent))

      ~H"""
      <div class="ov-task-worker">
        <div class="ov-task-worker-head">
          <button
            class="ov-task-worker-link"
            phx-click="focus_agent"
            phx-value-id={to_string(@agent.id)}
            title="Open this agent's full context"
          >
            {@agent.name || @agent.id} →
          </button>
          <span class={["ov-badge", "ov-badge--#{@agent.status}"]}>{badge_label(@agent.status)}</span>
        </div>

        <div :if={@agent.current_action} class="ov-agent-action">⚡ {@agent.current_action}</div>
        <div :if={@live_text} class="ov-agent-live">{@live_text}</div>

        <div :if={@children != []} class="ov-agent-children">
          <.agent_tree_node :for={child <- @children} agent={child} by_parent={@by_parent} />
        </div>
      </div>
      """
    end

    # Focus view: one agent's full observable state — its own context. Looked
    # up fresh from the live snapshot every render so it keeps updating.
    defp agent_focus(%{info: nil} = assigns) do
      ~H"""
      <div class="ov-focus">
        <button class="ov-focus-back" phx-click="unfocus_agent">← all agents</button>
        <div class="details-empty">
          <div class="details-empty-sub">Agent {@focus_id} is no longer available.</div>
        </div>
      </div>
      """
    end

    defp agent_focus(assigns) do
      ~H"""
      <div class="ov-focus">
        <button class="ov-focus-back" phx-click="unfocus_agent">← all agents</button>

        <div class="ov-agent-head">
          <span class="ov-agent-name">{@info.name || @info.id}</span>
          <span class={["ov-badge", "ov-badge--#{@info.status}"]}>{badge_label(@info.status)}</span>
        </div>

        <div :if={@info.prompt_summary} class="ov-focus-text">{@info.prompt_summary}</div>
        <div :if={@info.linked_todo} class="ov-focus-text">↳ {@info.linked_todo}</div>
        <div :if={@info.current_action} class="ov-agent-action">⚡ {@info.current_action}</div>

        <%!-- Primary content: this agent's messages, rendered like the main chat. --%>
        <div :if={@info.transcript_tail != []} class="ov-transcript-body ov-transcript-body--full">
          <.ov_agent_chat tail={@info.transcript_tail} />
        </div>

        <div :if={@info.result} class="ov-focus-section">
          <div class="ov-focus-label">contribution</div>
          <div class={["ov-worker-result", @info.status == :failed && "ov-worker-result--failed"]}>
            {@info.result}
          </div>
        </div>

        <div :if={@info.todos != []} class="ov-focus-section">
          <div class="ov-focus-label">sub-tasks</div>
          <div class="ov-todos">
            <div :for={todo <- @info.todos} class={["ov-todo", "ov-todo--#{todo.status}"]}>
              <span class="ov-todo-marker">{todo_marker(todo.status)}</span>
              <span class="ov-todo-text">{todo.content}</span>
            </div>
          </div>
        </div>

        <div :if={@info.conclusions != []} class="ov-focus-section">
          <div class="ov-focus-label">conclusions ({length(@info.conclusions)})</div>
          <div class="ov-conclusions ov-conclusions--full">
            <div
              :for={c <- @info.conclusions}
              class={["ov-conclusion", c.source != :stated && "ov-conclusion--derived"]}
            >
              <span class="ov-conclusion-iter">#{c.iteration}</span>
              {c.text}
            </div>
          </div>
        </div>

        <div class="ov-agent-footer">
          iter {@info.iteration} · {@info.usage.input_tokens}/{@info.usage.output_tokens} tok
          <%= if @info.cost_usd do %>
            · ${format_cost(@info.cost_usd)}
          <% end %>
        </div>
      </div>
      """
    end

    # Chat-style rendering of an agent's transcript tail — visually mirrors
    # the main chat: purple thinking blocks, tool rows pairing call → result,
    # plain text paragraphs. Deltas are pre-coalesced by AgentInfo.
    defp ov_agent_chat(assigns) do
      assigns = assign(assigns, :blocks, transcript_blocks(assigns.tail))

      ~H"""
      <div class="ov-chat">
        <%= for block <- @blocks do %>
          <%= case block do %>
            <% {:thinking, text} -> %>
              <div class="ov-chat-thinking">{text}</div>
            <% {:tool, call, result} -> %>
              <div class="ov-chat-tool">
                <span class="ov-chat-tool-call">→ {call}</span>
                <span :if={result} class="ov-chat-tool-result">← {result}</span>
              </div>
            <% {:error, text} -> %>
              <div class="ov-chat-error">⚠ {text}</div>
            <% {_kind, text} -> %>
              <div class="ov-chat-text">{text}</div>
          <% end %>
        <% end %>
      </div>
      """
    end

    # Pair each tool call with its immediately-following result, chat-row style.
    defp transcript_blocks([{:tool_call, call}, {:tool_result, result} | rest]),
      do: [{:tool, call, result} | transcript_blocks(rest)]

    defp transcript_blocks([{:tool_call, call} | rest]),
      do: [{:tool, call, nil} | transcript_blocks(rest)]

    defp transcript_blocks([{kind, text} | rest]), do: [{kind, text} | transcript_blocks(rest)]
    defp transcript_blocks([]), do: []

    # Snapshot ids are :main (atom) or subagent id strings; phx-value always
    # arrives as a string.
    defp find_agent(%{main: main, agents: agents}, focus_id) do
      cond do
        focus_id == nil -> nil
        focus_id == "main" -> main
        true -> Enum.find(agents, &(to_string(&1.id) == focus_id))
      end
    end

    defp badge_label(:waiting_gpu), do: "waiting gpu"
    defp badge_label(status), do: to_string(status)

    defp todo_marker(:completed), do: "✓"
    defp todo_marker(:in_progress), do: "◐"
    defp todo_marker(_), do: "○"

    defp format_args(args) when is_map(args) do
      case Jason.encode(args, pretty: true) do
        {:ok, json} -> json
        _ -> inspect(args, pretty: true, limit: :infinity)
      end
    end

    defp format_args(other), do: inspect(other, pretty: true)

    # Fold ONE run event into the socket. Extracted from `handle_info` so a
    # LiveView that reconnects mid-run can replay the events it missed through
    # exactly the same code that renders live ones — two rendering paths would
    # drift, and a replayed transcript must be indistinguishable from a live one.
    @spec apply_event(Phoenix.LiveView.Socket.t(), tuple()) :: Phoenix.LiveView.Socket.t()
    def apply_event(socket, {:content, text}) do
      msg_id = socket.assigns.pending_assistant_msg_id

      socket
      |> update(:stream_text, &(&1 <> text))
      |> update(:details_stream, &extend_or_prepend_text(&1, :assistant_text, msg_id, text))
    end

    def apply_event(socket, {:thinking, text}) do
      msg_id = socket.assigns.pending_assistant_msg_id

      update(socket, :details_stream, &extend_or_prepend_text(&1, :thinking, msg_id, text))
    end

    def apply_event(socket, {:tool_call, tc}) do
      event = %{type: :call, id: tc.id, name: tc.name, arguments: tc.arguments}
      action = action_label(tc.name, tc.arguments)
      msg_id = socket.assigns.pending_assistant_msg_id

      detail =
        new_detail(:tool_call, msg_id, %{
          tool_call_id: tc.id,
          name: tc.name,
          arguments: tc.arguments
        })

      socket
      |> update(:stream_events, &(&1 ++ [event]))
      |> update(:details_stream, &[detail | &1])
      |> assign(current_action: action)
    end

    def apply_event(socket, {:tool_result, tr}) do
      content = to_string(tr.content)
      is_error = tr.is_error || false

      event = %{
        type: :result,
        tool_call_id: tr.tool_call_id,
        content: content,
        is_error: is_error
      }

      msg_id = socket.assigns.pending_assistant_msg_id

      detail =
        new_detail(:tool_result, msg_id, %{
          tool_call_id: tr.tool_call_id,
          content: content,
          is_error: is_error
        })

      socket
      |> update(:stream_events, &(&1 ++ [event]))
      |> update(:details_stream, &[detail | &1])
      |> assign(current_action: nil)
    end

    def apply_event(socket, {:tool_ui, %{tool_call_id: id, kind: kind, payload: payload}}) do
      ui_entry = build_ui_entry(kind, payload, socket.assigns.cwd)
      msg_id = socket.assigns.pending_assistant_msg_id

      detail =
        new_detail(
          :tool_ui,
          msg_id,
          put_test_outcome(%{tool_call_id: id, ui: ui_entry}, kind, payload)
        )

      socket
      |> update(:stream_tool_ui, &Map.put(&1, id, ui_entry))
      |> update(:details_stream, &[detail | &1])
    end

    def apply_event(socket, {:iteration, n}) do
      detail = new_detail(:iteration, socket.assigns.pending_assistant_msg_id, %{n: n})
      update(socket, :details_stream, &[detail | &1])
    end

    def apply_event(socket, {:compaction, data}) do
      detail = new_detail(:compaction, socket.assigns.pending_assistant_msg_id, data)
      update(socket, :details_stream, &[detail | &1])
    end

    def apply_event(socket, {:subagent_spawn, data}) do
      detail = new_detail(:subagent_spawn, socket.assigns.pending_assistant_msg_id, data)
      update(socket, :details_stream, &[detail | &1])
    end

    def apply_event(socket, {:subagent_result, data}) do
      detail =
        new_detail(
          :subagent_result,
          socket.assigns.pending_assistant_msg_id,
          subagent_result_payload(data)
        )

      update(socket, :details_stream, &[detail | &1])
    end

    def apply_event(socket, {:structured_retry, data}) do
      detail = new_detail(:structured_retry, socket.assigns.pending_assistant_msg_id, data)
      update(socket, :details_stream, &[detail | &1])
    end

    def apply_event(socket, {:steer, data}) do
      detail = new_detail(:steer, socket.assigns.pending_assistant_msg_id, data)
      update(socket, :details_stream, &[detail | &1])
    end

    def apply_event(socket, {:model_call, data}) do
      detail = new_detail(:model_call, socket.assigns.pending_assistant_msg_id, data)
      update(socket, :details_stream, &[detail | &1])
    end

    def apply_event(socket, {:usage, usage}) do
      detail = new_detail(:usage, socket.assigns.pending_assistant_msg_id, %{usage: usage})
      update(socket, :details_stream, &[detail | &1])
    end

    def apply_event(socket, {:error, reason}) do
      detail =
        new_detail(:error, socket.assigns.pending_assistant_msg_id, %{reason: inspect(reason)})

      socket
      |> assign(error: inspect(reason))
      |> update(:details_stream, &[detail | &1])
    end

    def apply_event(socket, {:user_message_taken, text}) do
      update(socket, :messages, &mark_taken(&1, text))
    end

    def apply_event(socket, _other), do: socket

    @doc """
    The session as the Trace tab and `mix athena.trace` read it: the fields of
    `session_payload/1` that `ExAthena.Web.Trace.build/2` needs.
    """
    @spec trace_session(map()) :: map()
    def trace_session(a) do
      %{
        id: a.session_id,
        title: a.session_title,
        cwd: a.cwd,
        created_at: a.session_created_at,
        details_stream: a.details_stream
      }
    end

    @doc """
    The file the Trace tab's Save button sends: its name and its HTML, the same
    file `mix athena.trace` writes.
    """
    @spec trace_file(map()) :: {String.t(), String.t()}
    def trace_file(assigns) do
      session = trace_session(assigns)

      {ExAthena.Web.TraceExport.file_name(session),
       ExAthena.Web.TraceExport.html(session, Trace.helper_records(session))}
    end

    defp load_trace_helpers(socket) do
      socket
      |> assign(trace_helpers: Trace.helper_records(trace_session(socket.assigns)))
      |> refresh_trace()
    end

    # The drawing is kept in an assign and rebuilt only when what it draws
    # changes, not on every render (a 3,000-turn session takes about 40 ms).
    defp refresh_trace(%{assigns: %{details_tab: :trace}} = socket),
      do:
        assign(socket,
          trace: Trace.build(trace_session(socket.assigns), socket.assigns.trace_helpers)
        )

    defp refresh_trace(socket), do: socket

    # Fold one event and stamp `at` on the entries it added. Entries are stamped
    # only back to the head that was there before, so a resumed session's older
    # entries, saved without times, never take this one's.
    defp apply_timed(socket, event, at) do
      before = socket.assigns.details_stream |> List.first() |> then(&(&1 && &1.id))
      socket = apply_event(socket, event)

      if is_integer(at),
        do: update(socket, :details_stream, &stamp_new(&1, before, at)),
        else: socket
    end

    defp stamp_now(detail, socket) do
      case run_time(socket, :now) do
        at when is_integer(at) -> Map.put(detail, :at, at)
        nil -> detail
      end
    end

    defp stamp_added(stream, _before, nil), do: stream

    defp stamp_added(stream, before, at),
      do: stamp_new(stream, before |> List.first() |> then(&(&1 && &1.id)), at)

    defp stamp_new([%{id: id} | _] = stream, id, _at), do: stream

    defp stamp_new([entry | rest], before, at),
      do: [Map.put_new(entry, :at, at) | stamp_new(rest, before, at)]

    defp stamp_new([], _before, _at), do: []

    # `at` for an event of the running turn: `:now` for one arriving live, or
    # the ms since the run's start RunServer recorded for a replayed one.
    defp run_time(%{assigns: %{run_clock: %{mono: mono, offset_ms: offset}}}, :now),
      do: offset + System.monotonic_time(:millisecond) - mono

    defp run_time(%{assigns: %{run_clock: %{offset_ms: offset}}}, at) when is_integer(at),
      do: offset + at

    defp run_time(_socket, _at), do: nil

    defp snapshot_clock(socket, %{started_mono: mono, started_at: %DateTime{} = started_at}) do
      created = socket.assigns[:session_created_at] || started_at
      # A session that failed to load keeps the mount time as its start, which
      # is after the run began; a negative offset would put the run before it.
      %{mono: mono, offset_ms: max(DateTime.diff(started_at, created, :millisecond), 0)}
    end

    defp snapshot_clock(_socket, _snap), do: nil

    # A shell command that runs tests is judged the way the finish checks judge
    # it, so the trace and the checks agree on what passed.
    defp put_test_outcome(detail, :process, %{command: command} = payload) do
      if ExAthena.Provenance.test_command?(command) do
        outcome =
          ExAthena.Provenance.command_outcome(
            command,
            Map.get(payload, :exit_code),
            Map.get(payload, :stdout)
          )

        Map.put(detail, :test, outcome)
      else
        detail
      end
    end

    defp put_test_outcome(detail, _kind, _payload), do: detail

    # ---------------------------------------------------------------------------
    # Private helpers
    # ---------------------------------------------------------------------------

    defp start_agent_run(socket, text) do
      session_id = socket.assigns.session_id
      provider = socket.assigns.provider
      model = socket.assigns.model
      permission = Permission.parse(socket.assigns.permission)
      images = socket.assigns.pending_images
      provider_session_id = socket.assigns.provider_session_id

      image_data_urls =
        Enum.map(images, fn %{data: d, media_type: t} -> "data:#{t};base64,#{d}" end)

      user_msg = %{
        id: unique_id(),
        role: :user,
        text: text,
        images: image_data_urls,
        tool_events: [],
        status: nil
      }

      assistant_msg_id = unique_id()

      new_ex_msg =
        if images == [] do
          Messages.user(text)
        else
          parts =
            Enum.map(images, fn %{data: data, media_type: type} ->
              ContentPart.image(Base.decode64!(data), type)
            end)

          parts = if text != "", do: parts ++ [ContentPart.text(text)], else: parts
          Messages.user(parts)
        end

      ex_messages = socket.assigns.ex_messages ++ [new_ex_msg]

      # One orchestration blackboard per run (Overview tab). Host-started and
      # subscribed BEFORE the run begins, so no event can be missed. The
      # coordinator is observational only — a crash never affects the run.
      run_sid = "#{session_id}-run-#{assistant_msg_id}"
      {:ok, coordinator} = ExAthena.Orchestrator.Coordinator.start_for(run_sid)
      {:ok, initial_snapshot} = ExAthena.Orchestrator.Coordinator.subscribe(run_sid, self())

      # Run options as plain data — RunServer injects the pid-bound keys
      # (:on_event, :assigns ask_user, :coordinator) so they target the stable
      # per-session server, not this LiveView pid (which dies on a reconnect).
      run_opts =
        [
          provider: safe_atom(provider, :llamacpp),
          messages: ex_messages,
          tools: ExAthena.Tools.builtins() ++ [ExAthena.Tools.AskUser],
          # Conclusion summarizer is OFF for local thinking models: exo/Qwen3.5
          # ignore `/no_think` and req_llm's OpenAI path can't forward
          # `enable_thinking: false`, so the micro-call spends its whole budget
          # inside <think> and returns a fragment the quality gate discards. The
          # quality-gated raw thinking blob is already a good conclusion.
          #
          # Newer stacks can turn thinking off properly: Ollama 0.32 forwards
          # `reasoning_effort` on its OpenAI endpoint (verified with qwen3.8 —
          # `none` returns no reasoning at all). Set it in the settings modal;
          # once that is the norm this summarizer can be reconsidered.
          conclusion_summarizer: false,
          timeout_ms: 24 * 60 * 60 * 1000
        ]
        |> maybe_put_model(model)
        |> maybe_put_resume(provider_session_id)
        # The chat's id, so the file history each edit writes lines up with the
        # saved chat a rewind reads (ExAthena.Chats.rewind/3).
        |> Keyword.put(:session_id, session_id)
        |> apply_base_url(provider)
        |> maybe_put_cwd(socket.assigns.cwd)
        # Confine filesystem/bash/web access to the opened project by default
        # (override with EX_ATHENA_CONFINE=0).
        |> Keyword.put(:confine, ExAthena.confine_default?())

      started_at = DateTime.utc_now()
      started_mono = System.monotonic_time(:millisecond)

      run_clock = %{
        mono: started_mono,
        offset_ms: DateTime.diff(started_at, socket.assigns.session_created_at, :millisecond)
      }

      user_detail =
        :user_text |> new_detail(user_msg.id, %{text: text}) |> Map.put(:at, run_clock.offset_ms)

      messages = socket.assigns.messages ++ [user_msg]

      socket =
        assign(socket,
          messages: messages,
          ex_messages: ex_messages,
          session_title: socket.assigns.session_title || derive_title(messages),
          pending_images: [],
          streaming: true,
          streaming_task_pid: nil,
          stream_text: "",
          stream_events: [],
          stream_tool_ui: %{},
          current_action: nil,
          pending_assistant_msg_id: assistant_msg_id,
          run_clock: run_clock,
          details_stream: [user_detail | socket.assigns.details_stream],
          orchestrator: initial_snapshot,
          orchestrator_sid: run_sid,
          overview_focus: nil,
          ov_expanded: MapSet.new(),
          gpu_stats: gpu_stats(provider),
          error: nil
        )

      # Persist the session NOW (with the user turn) so RunServer has a file to
      # durably append the answer to, and a reconnect mid-run reopens the turn.
      socket = save_session(socket)

      # …then keep it current for the rest of the run, so the session is
      # inspectable at any moment rather than only at start and finish.
      socket =
        socket
        |> assign(session_sig: session_signature(socket.assigns))
        |> schedule_autosave()
        # A brand-new session only exists on disk as of the save above — refresh
        # so it appears in the sidebar now rather than after a manual toggle.
        |> assign_session_list(session_lister(), :keep)

      # Hand the run to the stable per-session owner, subscribing this LiveView up
      # front (no early event can race the subscription). The run now outlives a
      # reconnect; a remounting LiveView re-attaches via mount.
      {:ok, _} =
        ExAthena.Web.RunServer.start_run(session_id, %{
          run_opts: run_opts,
          assistant_msg_id: assistant_msg_id,
          run_sid: run_sid,
          coordinator: coordinator,
          subscriber: self(),
          permission: permission,
          started_mono: started_mono,
          started_at: started_at
        })

      {:noreply, push_session_url(socket)}
    end

    # Route the user's reply back into the run task blocked inside the `ask_user`
    # tool, then clear the pending question and resume the "thinking" indicator.
    # The run continues from where it paused — no new run is started.
    # Sending is an unambiguous "I'm done reading back": re-arm the chat thread's
    # auto-scroll so the user's own message can't land off-screen. Only the chat
    # thread — the details pane is not where they just typed.
    defp follow_new_output(socket),
      do: push_event(socket, "scroll_to_bottom", %{target: "messages"})

    defp answer_question(socket, answer) do
      q = socket.assigns.awaiting_question

      # Route through RunServer (keyed by the stable session id) so the answer
      # reaches the blocked run even after a reconnect replaced the LiveView pid.
      ExAthena.Web.RunServer.answer(socket.assigns.session_id, q.tool_call_id, answer)

      detail =
        :ask_user_answer
        |> new_detail(socket.assigns.pending_assistant_msg_id, %{
          question: q.question,
          answer: answer
        })
        |> stamp_now(socket)

      {:noreply,
       socket
       |> assign(awaiting_question: nil, current_action: "thinking…")
       |> follow_plan_approval(q, answer)
       |> update(:details_stream, &[detail | &1])}
    end

    # An approved plan moves the chat to the level the person approved it at, so
    # the next message does not start read only again. Only a plan approval the
    # runtime asked counts: a question the model wrote can offer the same words.
    defp follow_plan_approval(socket, %{kind: :plan_approval}, answer) do
      case Permission.level_after_approval(answer) do
        nil -> socket
        level -> assign(socket, permission: Atom.to_string(level))
      end
    end

    defp follow_plan_approval(socket, _question, _answer), do: socket

    defp approval?(%{kind: kind}) when kind in [:approval, :plan_approval], do: true
    defp approval?(_question), do: false

    defp queue_message(socket, text) do
      case ExAthena.Web.RunServer.push_message(socket.assigns.session_id, text) do
        :ok ->
          msg = %{
            id: unique_id(),
            role: :user,
            text: text,
            images: [],
            tool_events: [],
            status: nil,
            waiting: true,
            mid_run: true
          }

          update(socket, :messages, &(&1 ++ [msg]))

        {:error, :full} ->
          push_event(socket, "restore-chat-input", %{text: text})

        # The run ended between the keystroke and the push: give the text back.
        {:error, :not_running} ->
          push_event(socket, "restore-chat-input", %{text: text})
      end
    end

    # The oldest waiting message with this text is the one the run took.
    # After a reconnect, the messages the run has not taken yet show as waiting.
    defp show_waiting(socket, []), do: socket

    defp show_waiting(socket, texts) do
      shown = for %{waiting: true, text: t} <- socket.assigns.messages, do: t

      waiting =
        Enum.map(texts -- shown, fn text ->
          %{
            id: unique_id(),
            role: :user,
            text: text,
            images: [],
            tool_events: [],
            status: nil,
            waiting: true,
            mid_run: true
          }
        end)

      update(socket, :messages, &(&1 ++ waiting))
    end

    defp mark_taken(messages, text) do
      case Enum.find_index(messages, &(Map.get(&1, :waiting) == true and &1.text == text)) do
        nil -> messages
        i -> List.update_at(messages, i, &Map.delete(&1, :waiting))
      end
    end

    # Open folder and the signed root that /files/download and /files/preview
    # accept for it (issue #269). One function, so a future caller that sets the
    # cwd cannot leave the links pointing at the previous project.
    defp assign_cwd(socket, cwd) do
      assign(socket, cwd: cwd, file_links: file_links(cwd))
    end

    defp file_links(nil), do: nil
    defp file_links(cwd), do: %{root: cwd, token: FileLinks.sign_root(cwd)}

    # Assign a loaded session's data onto the socket. Shared by the load_session
    # event and the connected-mount restore path so both stay in lockstep.
    defp assign_session_data(socket, data) do
      # A run that was interrupted (killed server, crash, still in flight) never
      # got its assistant message appended — reopen it so its details render.
      data = restore_open_turn(data)
      tool_uis = Map.get(data, :tool_uis, %{})

      # A stored stream is not evidence that it is complete: the durable save
      # drops tool_events, so a reload can leave a turn with a few rows (or
      # none) while its snapshot holds the whole run. Backfill from the
      # snapshot in both cases — `nil` and merely-incomplete.
      details_stream =
        case Map.get(data, :details_stream) do
          nil -> hydrate_details_stream(data.display_messages, tool_uis)
          existing -> restore_details_stream(%{data | details_stream: existing}).details_stream
        end

      assign(socket,
        session_id: data.id,
        session_title: data.title,
        session_created_at: Map.get(data, :created_at, DateTime.utc_now()),
        provider: data.provider,
        model: data.model,
        model_query: "",
        model_open: false,
        # A chat saved before issue 322 stored a mode, not a level; it opens at
        # the default level.
        permission: Atom.to_string(Permission.parse(Map.get(data, :permission))),
        messages: data.display_messages,
        pending_images: [],
        ex_messages: data.ex_messages,
        provider_session_id: Map.get(data, :provider_session_id),
        record_version: Map.get(data, :record_version),
        tool_uis: tool_uis,
        expanded_uis: MapSet.new(),
        details_stream: details_stream,
        trace_helpers: %{},
        trace_selected: nil,
        pending_assistant_msg_id: nil,
        status: nil,
        error: nil,
        # Restored from disk so the Overview survives a reload after the run
        # ended. A live reattach overwrites this from the Coordinator, which is
        # authoritative while the run is still going.
        orchestrator: stored_orchestrator(data)
      )
      |> assign_cwd(Map.get(data, :cwd, socket.assigns.cwd))
      # The cwd is only known once the session is loaded, so the sidebar list is
      # built here — otherwise opening a session by URL shows an empty sidebar.
      |> assign_session_list(session_lister())
      # A session opened while the Trace tab shows draws its helpers' turns at once.
      |> then(&if(&1.assigns[:details_tab] == :trace, do: load_trace_helpers(&1), else: &1))
    end

    # Keep the browser URL on `/c/:session_id` so a reconnect re-mounts with the
    # active session id. No-op until the socket is connected (push_patch needs it).
    defp push_session_url(socket) do
      if connected?(socket),
        do: push_patch(socket, to: "/c/#{socket.assigns.session_id}", replace: true),
        else: socket
    end

    # ---------------------------------------------------------------------------
    # Autosave
    # ---------------------------------------------------------------------------

    # A session was written exactly twice per run — once at run start (with the
    # user turn) and once at completion. A long local run therefore showed
    # nothing on disk for its entire duration: reopening it mid-run, or looking
    # for it in the sidebar, surfaced only the opening question. This tick keeps
    # the persisted session current while the run is in flight.
    #
    # 5 s is far below a local model's 30-90 s turn, so the file is never more
    # than one turn stale, and `session_signature/1` skips the write entirely
    # when nothing changed — an idle tick costs no I/O. (The interval itself is
    # declared at the top of the module: attributes evaluate in source order, so
    # defining it here would make the handle_info above read `nil`.)

    @doc """
    Cheap fingerprint of everything `save_session/1` persists that can change
    mid-run. Compared against the last saved value so the tick only writes when
    the session actually moved.

    Hashes the whole structure rather than counting entries: content and
    thinking deltas EXTEND an existing `details_stream` entry instead of
    prepending a new one, so a length check would miss a streaming answer.
    """
    @spec session_signature(map()) :: integer()
    def session_signature(assigns) do
      :erlang.phash2({
        assigns.messages,
        assigns.details_stream,
        assigns.tool_uis,
        assigns.session_title,
        # The Overview is persisted too, so a turn whose only visible change is
        # orchestrator state (a todo completing, a worker returning) must still
        # trigger the write.
        Map.get(assigns, :orchestrator)
      })
    end

    # Idempotent: a reconnect re-attaches to a live run and must not stack a
    # second timer on top of the one the previous LiveView pid owned.
    defp schedule_autosave(socket) do
      if socket.assigns[:autosave_on] do
        socket
      else
        Process.send_after(
          self(),
          :autosave_session,
          Tuning.get(:ui, :autosave_interval_ms, @autosave_interval_ms)
        )

        assign(socket, autosave_on: true)
      end
    end

    # Another window went on with this chat (a turn in the terminal, a rewind)
    # since this page read it: this page's copy goes on as a new chat, so
    # neither side's work is written over.
    defp fork_if_moved(socket) do
      case Sessions.fork_if_moved(session_payload(socket.assigns)) do
        {:moved, new_id} ->
          {:ok,
           socket
           |> assign(session_id: new_id, record_version: nil)
           |> assign(
             notice: "This chat moved on in another window, so it goes on here as a new chat."
           )
           |> push_session_url()}

        :current ->
          {:ok, socket}

        # The copy could not be saved apart; a run would write into the moved
        # chat, so nothing is sent.
        {:error, _reason} ->
          {:error,
           assign(socket,
             error:
               "This chat moved on in another window and could not be copied, so nothing was sent. Open it again from the list."
           )}
      end
    end

    # The record step for the end of `ex_messages`: the record's history must
    # start with exactly these messages.
    defp record_step(id, ex_messages) do
      k = length(ex_messages)

      with true <- k > 0,
           {:ok, chat} <- ExAthena.Chats.load(id),
           true <-
             Enum.take(chat.messages, k) == Enum.map(ex_messages, &ExAthena.Chats.as_saved/1),
           %{uuid: uuid} <- Enum.at(chat.steps, k - 1) do
        {:ok, uuid}
      else
        _ -> :none
      end
    end

    defp snapshot_up_to(kept, fallback) do
      kept
      |> Enum.reverse()
      |> Enum.find_value(fallback, &Map.get(&1, :ex_snapshot))
    end

    defp rewind_failures([]), do: nil
    defp rewind_failures(paths), do: "Could not put back: " <> Enum.join(paths, ", ")

    # Another program (the terminal) running a reply in this chat holds it;
    # the page then saves nothing, so its question never lands mid-turn.
    defp chat_free(socket) do
      id = socket.assigns.session_id

      case ExAthena.Chats.hold(id) do
        :ok ->
          ExAthena.Chats.release(id)
          :ok

        {:error, :busy} ->
          :busy

        _ ->
          :ok
      end
    end

    defp current?(assigns) do
      case ExAthena.Chats.version(assigns.session_id) do
        {:ok, v} -> v == assigns[:record_version]
        _ -> true
      end
    end

    defp save_session(socket) do
      id = socket.assigns.session_id

      with :ok <- Sessions.save(session_payload(socket.assigns)),
           {:ok, version} <- ExAthena.Chats.version(id) do
        assign(socket, record_version: version)
      else
        _ -> socket
      end
    end

    @doc """
    The map persisted for a session.

    Includes the orchestrator snapshot: the Overview tab is fed by the
    Coordinator, which lives only in memory and is only re-subscribed while a
    run is still attachable. Without this, reloading the page after a run ended
    (or after a server restart) showed a blank Overview even though the whole
    run was on disk.
    """
    @spec session_payload(map()) :: map()
    def session_payload(a) do
      %{
        id: a.session_id,
        title: a.session_title,
        cwd: a.cwd,
        provider: a.provider,
        model: a.model,
        permission: a.permission,
        created_at: a.session_created_at,
        updated_at: DateTime.utc_now(),
        # A message still waiting is not sent yet; the file never says it was.
        display_messages: Enum.reject(a.messages, &(Map.get(&1, :waiting) == true)),
        ex_messages: a.ex_messages,
        provider_session_id: a.provider_session_id,
        record_version: Map.get(a, :record_version),
        tool_uis: a.tool_uis,
        details_stream: a.details_stream,
        orchestrator: Map.get(a, :orchestrator)
      }
    end

    @doc """
    What the currently-running worker is doing, for the main streaming line.

    While a worker runs — often many minutes — the orchestrator's own action is
    just "running spawn_agent…", which says nothing. The useful detail lives on
    `AgentInfo` but was only rendered in the Overview tab, so following a run
    meant switching tabs or reading the log.

    The DEEPEST running agent is the informative one: a parent that spawned a
    child is only waiting on it.
    """
    @spec active_worker_action(map() | nil) :: String.t() | nil
    def active_worker_action(%{agents: agents}) when is_list(agents) do
      agents
      |> Enum.filter(&(&1.status == :running))
      |> Enum.max_by(& &1.depth, fn -> nil end)
      |> case do
        nil ->
          nil

        agent ->
          "#{agent.name || agent.id} · #{agent.current_action || "starting…"} (iter #{agent.iteration})"
      end
    end

    def active_worker_action(_), do: nil

    @doc """
    Split a run's token use between the orchestrator and its workers.

    Per-agent totals are already tracked on `AgentInfo` and shown per row, but
    nothing aggregated them. The split is the interesting number: the
    orchestrator's context stays small by design (workers return summaries, not
    transcripts), so a large worker total against a small orchestrator total is
    the architecture behaving, not a leak.

    Nested subagents are counted with the workers — the agent list is flat and
    every depth carries its own usage.
    """
    @spec token_summary(map() | nil) :: map() | nil
    def token_summary(%{main: main, agents: agents}) when is_list(agents) do
      %{
        orchestrator: usage_of(main),
        workers:
          Enum.reduce(agents, %{input_tokens: 0, output_tokens: 0}, fn a, acc ->
            u = usage_of(a)

            %{
              input_tokens: acc.input_tokens + u.input_tokens,
              output_tokens: acc.output_tokens + u.output_tokens
            }
          end),
        agent_count: length(agents)
      }
    end

    def token_summary(_), do: nil

    defp usage_of(%{usage: %{} = u}),
      do: %{
        input_tokens: Map.get(u, :input_tokens, 0),
        output_tokens: Map.get(u, :output_tokens, 0)
      }

    defp usage_of(_), do: %{input_tokens: 0, output_tokens: 0}

    @doc false
    @spec fmt_tokens(map()) :: String.t()
    def fmt_tokens(%{input_tokens: input, output_tokens: output}),
      do: "#{compact_count(input)}/#{compact_count(output)} tok"

    # Worker totals run to millions on a long run; raw digits are unreadable in
    # a one-line summary.
    defp compact_count(n), do: ExAthena.Web.Trace.compact(n)

    @doc """
    The Overview snapshot to persist for a run that has just finished.

    Prefers the coordinator's own state over this LiveView's assign, then applies
    the run's `Result` to close it out. The assign is only ever as fresh as the
    last batched `{:orchestrator_update, _, _}`, and that 250 ms flush loses the
    race against the completion save below — so the terminal snapshot never
    reached disk and a reopened session showed a finished run still running.
    """
    @spec terminal_orchestrator(String.t() | nil, map() | nil, ExAthena.Result.t()) :: map() | nil
    def terminal_orchestrator(run_sid, current, result) do
      case live_snapshot(run_sid) || current do
        nil -> nil
        snapshot -> ExAthena.Orchestrator.Coordinator.finalize(snapshot, result)
      end
    end

    defp live_snapshot(nil), do: nil

    defp live_snapshot(run_sid) do
      case ExAthena.Orchestrator.Coordinator.snapshot(run_sid) do
        {:ok, snapshot} -> snapshot
        _ -> nil
      end
    end

    @doc "The orchestrator snapshot stored with a session, if any."
    @spec stored_orchestrator(map()) :: map() | nil
    def stored_orchestrator(data), do: Map.get(data, :orchestrator)

    # ---------------------------------------------------------------------------
    # Details-stream helpers
    # ---------------------------------------------------------------------------

    # Build the chronological (oldest-first) inline items for one assistant turn
    # in the main messages pane, derived from the details_stream (newest-first).
    # Interleaves assistant text segments, tool calls (paired with their result),
    # and subagent activity in the exact order they actually occurred.
    defp message_items(details_stream, msg_id) when is_list(details_stream) do
      entries =
        details_stream
        |> Enum.filter(&(&1.message_id == msg_id))
        |> Enum.reverse()

      results =
        for %{type: :tool_result, payload: %{tool_call_id: id}} = e <- entries,
            into: %{},
            do: {id, e}

      sub_results =
        for %{type: :subagent_result, payload: %{id: id}} = e <- entries, into: %{}, do: {id, e}

      Enum.flat_map(entries, fn
        %{type: :assistant_text} = e ->
          [{:text, e}]

        %{type: :thinking} = e ->
          [{:thinking, e}]

        %{type: :tool_call} = e ->
          [{:tool, e, Map.get(results, e.payload.tool_call_id)}]

        %{type: :subagent_spawn} = e ->
          [{:subagent, e, Map.get(sub_results, Map.get(e.payload, :id))}]

        _ ->
          []
      end)
    end

    defp message_items(_, _), do: []

    @doc false
    # Surface a `finish` deliverable as a final assistant-text item so it renders
    # as the chat answer. Skipped when the same text was already streamed as prose
    # (avoids duplicating it). details_stream is newest-first, so prepending makes
    # the deliverable the last item chronologically (after the finish tool row).
    def maybe_surface_deliverable(details_stream, msg_id, stream_text, %{
          finish_reason: :submitted,
          deliverable: d
        })
        when is_binary(d) and d != "" do
      trimmed = String.trim(d)

      cond do
        trimmed == "" -> details_stream
        is_binary(stream_text) and String.contains?(stream_text, trimmed) -> details_stream
        already_streamed_text?(details_stream, msg_id, trimmed) -> details_stream
        true -> [new_detail(:assistant_text, msg_id, %{text: d}) | details_stream]
      end
    end

    def maybe_surface_deliverable(details_stream, _msg_id, _stream_text, _result),
      do: details_stream

    defp already_streamed_text?(details_stream, msg_id, trimmed) do
      Enum.any?(details_stream, fn
        %{type: :assistant_text, message_id: ^msg_id, payload: %{text: t}} when is_binary(t) ->
          String.contains?(t, trimmed)

        _ ->
          false
      end)
    end

    # Merge settings-derived provider options without clobbering any the caller
    # already set — an explicit opt always wins over a saved setting.
    defp new_detail(type, message_id, payload) do
      %{
        id: unique_id(),
        type: type,
        message_id: message_id,
        payload: payload
      }
    end

    # The boundary event's :text is a worker's full report, already rendered
    # once as the spawn_agent call's ordinary :tool_result (which also carries
    # the runtime footer — worker id, quota remaining — that this event never
    # has). Storing the same report a second time here doubled every worker's
    # footprint in the session file, since details_stream is persisted verbatim
    # by session_payload/1 (issue #264). Keep only what a reader still needs
    # from this event: the id message_items/2 pairs it by, and a length.
    defp subagent_result_payload(%{id: id} = data) do
      %{id: id, len: data |> Map.get(:text, "") |> to_string() |> byte_size()}
    end

    # Stream is stored newest-first. If the head matches the same type and
    # message_id (e.g. successive :content deltas during one turn), extend the
    # existing entry's text instead of creating a new one.
    defp extend_or_prepend_text(stream, _type, _msg_id, ""), do: stream

    defp extend_or_prepend_text(
           [%{type: t, message_id: m, payload: %{text: existing} = pl} = head | rest],
           t,
           m,
           text
         ) do
      [%{head | payload: %{pl | text: existing <> text}} | rest]
    end

    defp extend_or_prepend_text(stream, type, msg_id, text) do
      [new_detail(type, msg_id, %{text: text}) | stream]
    end

    # Rebuild details_stream from legacy persisted state (display messages +
    # tool_uis). Used when loading a session that pre-dates details_stream
    # persistence. Returns newest-first.
    defp hydrate_details_stream(messages, tool_uis) when is_list(messages) do
      messages
      |> Enum.flat_map(&message_to_details(&1, tool_uis))
      |> Enum.reverse()
    end

    defp hydrate_details_stream(_, _), do: []

    defp message_to_details(%{role: :user, id: id, text: text}, _tool_uis) do
      [new_detail(:user_text, id, %{text: text})]
    end

    defp message_to_details(
           %{role: :assistant, id: id, text: text, tool_events: events},
           tool_uis
         ) do
      calls = Enum.filter(events, &(&1.type == :call))

      results_by_id =
        events |> Enum.filter(&(&1.type == :result)) |> Map.new(&{&1.tool_call_id, &1})

      tool_details =
        Enum.flat_map(calls, fn call ->
          call_detail =
            new_detail(:tool_call, id, %{
              tool_call_id: call.id,
              name: call.name,
              arguments: call.arguments
            })

          result_detail =
            case Map.get(results_by_id, call.id) do
              nil ->
                []

              r ->
                [
                  new_detail(:tool_result, id, %{
                    tool_call_id: call.id,
                    content: r.content,
                    is_error: r.is_error
                  })
                ]
            end

          ui_detail =
            case Map.get(tool_uis, call.id) do
              nil -> []
              ui -> [new_detail(:tool_ui, id, %{tool_call_id: call.id, ui: ui})]
            end

          [call_detail] ++ result_detail ++ ui_detail
        end)

      text_detail =
        if text && text != "",
          do: [new_detail(:assistant_text, id, %{text: text})],
          else: []

      tool_details ++ text_detail
    end

    defp message_to_details(_, _), do: []

    defp build_ui_entry(:diff, %{path: path, before: before, after: after_text}, cwd) do
      before_lines = String.split(before, "\n")
      after_lines = String.split(after_text, "\n")

      all_lines =
        List.myers_difference(before_lines, after_lines)
        |> Enum.flat_map(fn
          {:eq, lines} -> Enum.map(lines, &{:eq, &1})
          {:ins, lines} -> Enum.map(lines, &{:ins, &1})
          {:del, lines} -> Enum.map(lines, &{:del, &1})
        end)

      changed = Enum.count(all_lines, fn {k, _} -> k != :eq end)

      if changed == 0 do
        nil
      else
        total = length(all_lines)
        ctx = 3

        keep =
          all_lines
          |> Enum.with_index()
          |> Enum.filter(fn {{k, _}, _} -> k != :eq end)
          |> Enum.flat_map(fn {_, i} ->
            Enum.to_list(max(0, i - ctx)..min(total - 1, i + ctx))
          end)
          |> MapSet.new()

        visible =
          all_lines
          |> Enum.with_index()
          |> Enum.reduce({[], nil}, fn {{kind, line}, i}, {acc, last} ->
            if MapSet.member?(keep, i) do
              gap =
                case last do
                  nil when i > 0 -> [{:gap, "… #{i} lines"}]
                  prev when i > prev + 1 -> [{:gap, "… #{i - prev - 1} lines"}]
                  _ -> []
                end

              {acc ++ gap ++ [{kind, line}], i}
            else
              {acc, last}
            end
          end)
          |> elem(0)

        display = Enum.take(visible, Tuning.get(:ui, :max_diff_lines, @max_diff_lines))

        %{
          kind: :diff,
          path: relpath(path, cwd),
          lines: display,
          total_lines: total,
          changed_lines: changed,
          shown: length(visible),
          truncated: length(visible) > Tuning.get(:ui, :max_diff_lines, @max_diff_lines)
        }
      end
    end

    defp build_ui_entry(
           :process,
           %{command: cmd, exit_code: code, stdout: out, duration_ms: ms},
           _cwd
         ) do
      %{
        kind: :process,
        command: cmd,
        exit_code: code,
        stdout: truncate(out, 10_000),
        duration_ms: ms
      }
    end

    defp build_ui_entry(:file, %{path: path, content: content}, cwd) do
      %{kind: :file, path: relpath(path, cwd), content: truncate(content, 8_000)}
    end

    defp build_ui_entry(_kind, _payload, _cwd), do: nil

    defp relpath(path, nil), do: path
    defp relpath(path, cwd), do: Path.relative_to(path, cwd)

    defp fetch_git_diff(nil), do: nil

    defp fetch_git_diff(cwd) do
      # All working-tree changes vs HEAD — including untracked (new) files —
      # via the shared ExAthena.GitDiff (same source the TUI Changes tab uses).
      case ExAthena.GitDiff.build(cwd) do
        {:ok, ""} -> []
        {:ok, diff} -> parse_git_diff(diff)
        {:error, _} -> nil
      end
    end

    defp parse_git_diff(raw) do
      raw
      |> String.split("\n")
      |> Enum.map(fn line ->
        cond do
          String.starts_with?(line, "diff --git") -> {:header, line}
          String.starts_with?(line, "index ") -> {:meta, line}
          String.starts_with?(line, "new file") -> {:meta, line}
          String.starts_with?(line, "deleted file") -> {:meta, line}
          String.starts_with?(line, "Binary files") -> {:meta, line}
          String.starts_with?(line, "--- ") -> {:file_a, line}
          String.starts_with?(line, "+++ ") -> {:file_b, line}
          String.starts_with?(line, "@@") -> {:hunk, line}
          String.starts_with?(line, "+") -> {:ins, line}
          String.starts_with?(line, "-") -> {:del, line}
          true -> {:ctx, line}
        end
      end)
    end

    defp diff_mark(:ins), do: "+"
    defp diff_mark(:del), do: "−"
    defp diff_mark(:eq), do: " "
    defp diff_mark(:gap), do: ""

    defp action_label("read", args) do
      path = Map.get(args, "path", "")
      "Reading · #{Path.basename(path)}"
    end

    defp action_label("bash", args) do
      cmd = args |> Map.get("command", "") |> String.slice(0, 60)
      "Shell · #{cmd}"
    end

    defp action_label("grep", args) do
      pattern = Map.get(args, "pattern", "")
      "Grep · #{pattern}"
    end

    defp action_label("glob", args) do
      pattern = Map.get(args, "pattern", "")
      "Glob · #{pattern}"
    end

    defp action_label("write", args) do
      path = Map.get(args, "path", "")
      "Writing · #{Path.basename(path)}"
    end

    defp action_label("edit", args) do
      path = Map.get(args, "path", "")
      "Editing · #{Path.basename(path)}"
    end

    defp action_label("apply_patch", args) do
      path = Map.get(args, "path", "")
      "Patching · #{Path.basename(path)}"
    end

    defp action_label("web_fetch", args) do
      url = Map.get(args, "url", "")
      "Fetching · #{truncate(url, 50)}"
    end

    defp action_label("todo_write", _), do: "Updating todos"

    defp action_label(name, _), do: name

    defp derive_title([]), do: "Untitled"

    defp derive_title(messages) do
      messages
      |> Enum.find(&(&1.role == :user))
      |> case do
        nil -> "Untitled"
        %{text: text} when is_binary(text) and text != "" -> truncate(text, 60)
        _ -> "[Image]"
      end
    end

    # One call per provider: base_url/api-key resolution, the local daemons, the
    # Claude Code CLI and JSON-spec catalogs (OpenRouter et al) are all behind
    # `ExAthena.list_models/2` now, so the picker no longer needs a clause — or a
    # config lookup — per backend.
    #
    # Ollama additionally surfaces its cloud catalog (names suffixed `-cloud`):
    # listing needs no auth, running them needs `ollama signin`. It fails soft, so
    # an offline machine still shows the locally installed models.
    #
    # Fail-soft overall: the dropdown falls back to free-text entry, and an error
    # here must not take the LiveView down.
    defp fetch_models(provider) when is_binary(provider) and provider != "" do
      case safe_atom(provider, nil) do
        nil ->
          []

        provider_atom ->
          provider_atom
          |> ExAthena.list_models(include_cloud: provider_atom == :ollama)
          |> case do
            {:ok, models} -> models |> Enum.map(& &1.id) |> Enum.uniq() |> Enum.sort()
            {:error, _reason} -> []
          end
      end
    end

    defp fetch_models(_), do: []

    # Commit a chosen/typed model, closing the dropdown. Blank input is ignored so
    # the current model is never wiped to "".
    defp commit_model(socket, value) do
      case value |> to_string() |> String.trim() do
        "" -> assign(socket, model_open: false)
        model -> assign(socket, model: model, model_query: "", model_open: false)
      end
    end

    defp default_provider do
      Application.get_env(:ex_athena, :default_provider, :llamacpp) |> to_string()
    end

    defp default_model(provider) do
      atom = safe_atom(provider, :llamacpp)

      Application.get_env(:ex_athena, atom, [])[:model] ||
        spec_default_model(atom) ||
        "llama3.1"
    end

    defp spec_default_model(atom) do
      case ExAthena.Config.provider_spec(atom) do
        {:ok, %{default_model: m}} when is_binary(m) and m != "" -> m
        _ -> nil
      end
    end

    # Case-insensitive substring filter for the model search box, capped so a
    # provider with hundreds of models (OpenRouter) never renders them all.
    @model_results_cap 60
    @doc false
    def filter_models(models, query) do
      q = query |> to_string() |> String.trim() |> String.downcase()

      models
      |> Enum.filter(fn m -> q == "" or String.contains?(String.downcase(m), q) end)
      |> Enum.take(Tuning.get(:ui, :model_results_cap, @model_results_cap))
    end

    defp apply_base_url(opts, "llamacpp") do
      configured = Application.get_env(:ex_athena, :llamacpp, [])[:base_url]
      Keyword.put_new(opts, :base_url, configured || "http://localhost:8080")
    end

    defp apply_base_url(opts, "ollama") do
      configured = Application.get_env(:ex_athena, :ollama, [])[:base_url]
      Keyword.put_new(opts, :base_url, configured || "http://localhost:11434")
    end

    defp apply_base_url(opts, "exo") do
      configured = Application.get_env(:ex_athena, :exo, [])[:base_url]
      Keyword.put_new(opts, :base_url, configured || "http://localhost:52415")
    end

    defp apply_base_url(opts, _), do: opts

    defp maybe_put_model(opts, m) when is_binary(m) and m != "", do: Keyword.put(opts, :model, m)
    defp maybe_put_model(opts, _), do: opts

    defp toggle_member(set, key) do
      if MapSet.member?(set, key), do: MapSet.delete(set, key), else: MapSet.put(set, key)
    end

    # Current request-queue slot cap for the (string) provider selection.
    defp current_queue_slots(provider) when is_binary(provider) do
      provider
      |> safe_atom(:llamacpp)
      |> ExAthena.Config.request_queue_max_depth()
    end

    # GPU gate pressure for the Overview header. Computed on coordinator
    # updates (≤ ~4/s) — never inside render.
    defp gpu_stats(provider) when is_binary(provider) do
      atom = safe_atom(provider, :llamacpp)

      %{
        provider: atom,
        depth: ExAthena.RequestQueue.depth(atom),
        max: ExAthena.Config.request_queue_max_depth(atom),
        waiting: ExAthena.RequestQueue.waiting_count(atom)
      }
    end

    # Continue the provider-side conversation (e.g. a Claude Code CLI session)
    # captured from the previous Result. Providers without server-side session
    # state never populate it, so this stays provider-agnostic.
    defp maybe_put_resume(opts, sid) when is_binary(sid) and sid != "",
      do: Keyword.put(opts, :resume, sid)

    defp maybe_put_resume(opts, _), do: opts

    defp maybe_put_cwd(opts, cwd) when is_binary(cwd), do: Keyword.put(opts, :cwd, cwd)
    defp maybe_put_cwd(opts, _), do: opts

    defp safe_atom(str, default) when is_binary(str) do
      String.to_existing_atom(str)
    rescue
      _ -> default
    end

    defp unique_id, do: :crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)

    defp format_cost(nil), do: "0.0000"
    defp format_cost(n), do: :erlang.float_to_binary(n / 1.0, decimals: 4)

    defp format_dt(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %d %H:%M")
    defp format_dt(_), do: ""

    defp preview_args(args) when is_map(args) and map_size(args) == 0, do: ""

    defp preview_args(args) when is_map(args) do
      args |> Enum.map(fn {k, v} -> "#{k}: #{truncate(inspect(v), 50)}" end) |> Enum.join(", ")
    end

    defp preview_args(other), do: inspect(other)

    defp summarize(text) do
      text = String.trim_trailing(to_string(text), "\n")
      lines = String.split(text, "\n")
      first = lines |> List.first("") |> truncate(120)
      if length(lines) > 1, do: "#{first} · #{length(lines)} lines", else: first
    end

    defp truncate(text, limit) when is_binary(text) do
      if byte_size(text) <= limit, do: text, else: String.slice(text, 0, limit) <> "…"
    end

    defp truncate(other, limit), do: truncate(to_string(other), limit)

    defp complete_path(""), do: ""

    defp complete_path(path) do
      {dir, prefix} =
        if String.ends_with?(path, "/") do
          {path, ""}
        else
          {Path.dirname(path), Path.basename(path)}
        end

      case File.ls(dir) do
        {:ok, entries} ->
          entries
          |> Enum.filter(&String.starts_with?(&1, prefix))
          |> Enum.filter(&File.dir?(Path.join(dir, &1)))
          |> Enum.sort()
          |> case do
            [] ->
              path

            [single] ->
              Path.join(dir, single) <> "/"

            many ->
              cp = common_prefix(many)
              filled = if cp == "" or cp == prefix, do: hd(many), else: cp
              Path.join(dir, filled)
          end

        _ ->
          path
      end
    end

    defp common_prefix([]), do: ""
    defp common_prefix([s]), do: s

    defp common_prefix([h | t]) do
      Enum.reduce(t, h, fn s, acc ->
        acc
        |> String.graphemes()
        |> Enum.zip(String.graphemes(s))
        |> Enum.take_while(fn {a, b} -> a == b end)
        |> Enum.map_join(&elem(&1, 0))
      end)
    end
  end
end
