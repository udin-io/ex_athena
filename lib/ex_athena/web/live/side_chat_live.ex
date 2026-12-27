if ExAthena.Web.Packages.installed?() do
  defmodule ExAthena.Web.Live.SideChatLive do
    @moduledoc """
    The discussion of one point, drawn in the right-hand panel.

    A LiveView of its own inside `ExAthena.Web.Live.ChatLive`: the run server
    sends a run's events to the process that shows it, and the main chat's page
    already listens to the main chat's run. The page passes the chat, the point
    and the side chat in the signed session, so no id comes from the browser.

    When the point is closed it sends its parent `{:point_closed, chat}`.
    """
    use Phoenix.LiveView

    import ExAthena.Web.ChatComponents, only: [ask_card: 1]

    alias ExAthena.Chats.{Point, PointAssistant}
    alias ExAthena.Loop.Terminations
    alias ExAthena.Web.{Markdown, RunServer, SideChat}

    @impl true
    def mount(_params, %{"chat" => chat, "point" => point, "side_chat" => id}, socket) do
      socket =
        assign(socket,
          chat: chat,
          id: id,
          point: nil,
          messages: [],
          loading: true,
          missing: false,
          streaming: false,
          stream_text: "",
          action: nil,
          question: nil,
          error: nil,
          # The closing form: nil, or how its draft stands.
          closing: nil,
          conclusion: "",
          typed: false
        )

      if connected?(socket), do: {:ok, load(socket, point)}, else: {:ok, socket}
    end

    defp load(socket, point_id) do
      with {:ok, point} <- Point.fetch(socket.assigns.chat, point_id),
           {:ok, data} <- SideChat.load(socket.assigns.id) do
        socket
        |> assign(point: point, messages: data.display_messages, loading: false)
        |> attach()
      else
        _ -> assign(socket, loading: false, missing: true)
      end
    end

    # A run going when the page opens (a reload, another tab) is picked up where
    # it stands.
    defp attach(socket) do
      case RunServer.attach(socket.assigns.id, self()) do
        {:ok, run} ->
          socket
          |> watch_run()
          |> assign(
            streaming: true,
            stream_text: run.stream_text,
            action: run.current_action,
            question: run.awaiting_question
          )

        {:error, :not_running} ->
          socket
      end
    end

    # A run server that dies sends no last message; this says so.
    defp watch_run(socket) do
      if pid = RunServer.whereis(socket.assigns.id), do: Process.monitor(pid)
      socket
    end

    # ── What the person does ─────────────────────────────────────────

    @impl true
    def handle_event("side_send", %{"text" => text}, socket) when is_binary(text) do
      text = String.trim(text)

      if text == "" or socket.assigns.streaming or is_nil(socket.assigns.point) do
        {:noreply, socket}
      else
        {:noreply, send_message(socket, text)}
      end
    end

    def handle_event("side_stop", _params, socket) do
      case RunServer.stop_run(socket.assigns.id) do
        :ok -> {:noreply, assign(socket, action: "stopping…")}
        {:error, :not_running} -> {:noreply, idle(socket)}
      end
    end

    def handle_event("answer_option", %{"option" => answer}, socket) when is_binary(answer) do
      case socket.assigns.question do
        %{tool_call_id: call, options: options} ->
          if answer in options, do: RunServer.answer(socket.assigns.id, call, answer)
          {:noreply, assign(socket, question: nil)}

        nil ->
          {:noreply, socket}
      end
    end

    def handle_event("close_point", _params, %{assigns: %{point: %Point{}}} = socket) do
      if socket.assigns.streaming,
        do: {:noreply, socket},
        else: {:noreply, start_closing(socket)}
    end

    def handle_event("keep_discussing", _params, socket) do
      {:noreply, socket |> cancel_async(:draft) |> assign(closing: nil)}
    end

    def handle_event("conclusion_typed", %{"conclusion" => text}, socket) when is_binary(text) do
      {:noreply, assign(socket, conclusion: text, typed: String.trim(text) != "")}
    end

    def handle_event("conclude", %{"conclusion" => text}, %{assigns: %{point: %Point{}}} = socket)
        when is_binary(text) do
      %{chat: chat, point: point} = socket.assigns

      case Point.conclude(chat, point.id, text) do
        {:ok, _point} ->
          send(socket.parent_pid, {:point_closed, chat})
          {:noreply, socket |> cancel_async(:draft) |> assign(closing: nil)}

        {:error, :blank} ->
          {:noreply, assign(socket, error: "Write one line first.")}

        {:error, _reason} ->
          {:noreply, assign(socket, error: "This point could not be saved. Try again.")}
      end
    end

    # Anything the page never sends.
    def handle_event(_event, _params, socket), do: {:noreply, socket}

    defp send_message(socket, text) do
      case SideChat.send_message(socket.assigns.id, socket.assigns.point, text) do
        {:ok, data} ->
          socket
          |> watch_run()
          |> assign(
            messages: data.display_messages,
            streaming: true,
            stream_text: "",
            action: nil,
            question: nil,
            error: nil,
            closing: nil
          )
          |> push_event("scroll_to_bottom", %{target: "side-messages"})

        {:error, _reason} ->
          socket
          |> assign(error: "This message could not be sent. Try again.")
          |> push_event("restore-chat-input", %{target: "side-input", text: text})
      end
    end

    defp start_closing(socket) do
      %{point: point, messages: messages, id: id} = socket.assigns
      turns = for %{role: role, text: text} <- messages, text != "", do: {role, text}
      socket = assign(socket, conclusion: "", typed: false, error: nil)

      # With nothing said yet there is nothing to draft from.
      if turns == [] do
        assign(socket, closing: :ready)
      else
        socket
        |> assign(closing: :drafting)
        |> start_async(:draft, fn -> draft(id, point, turns) end)
      end
    end

    defp draft(id, point, turns) do
      with {:ok, data} <- SideChat.load(id),
           do: PointAssistant.conclusion(point.quote, turns, SideChat.small_call(data))
    end

    @impl true
    def handle_async(:draft, _result, %{assigns: %{closing: nil}} = socket),
      do: {:noreply, socket}

    # What the person typed meanwhile stays.
    def handle_async(:draft, {:ok, {:ok, line}}, socket) do
      socket = assign(socket, closing: :ready)

      if socket.assigns.typed,
        do: {:noreply, socket},
        else: {:noreply, assign(socket, conclusion: line, closing: :drafted)}
    end

    def handle_async(:draft, _failed, socket), do: {:noreply, assign(socket, closing: :failed)}

    # ── What the run says ────────────────────────────────────────────

    @impl true
    def handle_info({:athena, {:content, text}}, socket) when is_binary(text),
      do: {:noreply, update(socket, :stream_text, &(&1 <> text))}

    def handle_info({:athena, {:tool_call, %{name: name}}}, socket),
      do: {:noreply, assign(socket, action: action(name))}

    def handle_info({:athena, {:tool_result, _result}}, socket),
      do: {:noreply, assign(socket, action: nil)}

    # A local server often takes one request at a time, and the main chat may
    # hold it.
    def handle_info({:athena, {:queue_wait, %{status: :waiting}}}, socket),
      do: {:noreply, assign(socket, action: "Waiting for the model to finish another reply")}

    def handle_info({:athena, {:queue_wait, _}}, socket),
      do: {:noreply, assign(socket, action: nil)}

    def handle_info({:athena_ask_user, question}, socket),
      do: {:noreply, assign(socket, question: question, action: nil)}

    # The run server saved the reply before it sent this.
    def handle_info({:athena_done, result}, socket) do
      socket = idle(socket)

      socket =
        case SideChat.load(socket.assigns.id) do
          {:ok, data} -> assign(socket, messages: data.display_messages)
          _ -> assign(socket, missing: true)
        end

      if Terminations.success?(result.finish_reason) or
           Terminations.interrupted?(result.finish_reason),
         do: {:noreply, socket},
         else: {:noreply, failed(socket, result.halted_reason)}
    end

    def handle_info({:athena_error, reason}, socket),
      do: {:noreply, socket |> idle() |> failed(reason)}

    def handle_info({:DOWN, _ref, :process, _pid, _reason}, socket) do
      if socket.assigns.streaming and not RunServer.running?(socket.assigns.id),
        do: {:noreply, socket |> idle() |> failed(nil)},
        else: {:noreply, socket}
    end

    def handle_info(_message, socket), do: {:noreply, socket}

    defp idle(socket),
      do: assign(socket, streaming: false, stream_text: "", action: nil, question: nil)

    defp failed(socket, reason) do
      assign(socket,
        error: "The agent could not finish its reply. " <> SideChat.failure_text(reason)
      )
    end

    defp action(name) when name in ~w(read read_summary), do: "Reading a file"
    defp action(name) when name in ~w(glob grep), do: "Searching the files"
    defp action(name) when name in ~w(web_fetch web_search), do: "Looking on the web"
    defp action(_name), do: "Looking something up"

    # ── Page ─────────────────────────────────────────────────────────

    @impl true
    def render(assigns) do
      ~H"""
      <%= cond do %>
        <% @loading -> %>
          <div class="points-status" role="status">Opening the side chat…</div>
        <% @missing -> %>
          <div class="points-status points-status--error" role="alert">
            This side chat is gone. Go back to all points and press Continue to start it again.
          </div>
        <% true -> %>
          <div class="side-thread">
            <div
              id="side-messages"
              class="side-messages"
              phx-hook="ScrollToBottom"
              data-streaming={to_string(@streaming)}
            >
              <div :if={@messages == [] and not @streaming} class="side-empty">
                <p>Ask anything about this point. The agent knows the chat up to this reply.</p>
                <p>Your main chat stays as it is.</p>
              </div>

              <div
                :for={message <- @messages}
                id={"side-#{message.id}"}
                class={["side-msg", "side-msg--#{message.role}"]}
              >
                <div class="side-msg-role">{if message.role == :user, do: "you", else: "agent"}</div>
                <%= cond do %>
                  <% message.role == :user -> %>
                    <div class="msg-body side-msg-typed">{message.text}</div>
                  <% String.trim(message.text) == "" -> %>
                    <div class="side-msg-none">The reply stopped before any text.</div>
                  <% true -> %>
                    <div class="msg-body md">{Markdown.render(message.text)}</div>
                <% end %>
              </div>

              <div :if={@streaming} class="side-msg side-msg--assistant" id="side-streaming">
                <div class="side-msg-role">
                  agent <span class="thinking-dot">●</span>
                  <span class="side-action">{@action || (@stream_text == "" && "Thinking") || ""}</span>
                </div>
                <div class="msg-body side-msg-typed">{@stream_text}</div>
              </div>
            </div>
            <div class="jump-slot" id="side-messages-jump" phx-update="ignore"></div>
          </div>

          <div :if={@error} class="points-status points-status--error" role="alert">{@error}</div>

          <div class="side-foot">
            <.ask_card :if={@question} question={@question} />

            <%= if @closing do %>
              <form id="conclusion-form" phx-change="conclusion_typed" phx-submit="conclude">
                <label class="side-label" for={conclusion_id(@closing)}>
                  What did you settle? This one line goes to the main chat.
                </label>
                <%!-- A drafted line comes in a field of its own: the browser keeps
                      what is in a field the person is in, and would drop it. --%>
                <textarea
                  id={conclusion_id(@closing)}
                  class="input-textarea side-conclusion"
                  name="conclusion"
                  rows="2"
                  maxlength="300"
                  phx-mounted={Phoenix.LiveView.JS.focus()}
                >{@conclusion}</textarea>
                <div class="side-hint" role="status">
                  <span :if={@closing == :drafting}>Writing a first version. You can type your own.</span>
                  <span :if={@closing == :drafted}>The agent wrote this. Change what you like.</span>
                  <span :if={@closing == :failed}>
                    The agent could not write a first version. Type it yourself.
                  </span>
                </div>
                <div class="side-buttons">
                  <button type="submit" class="point-btn point-btn--main">Save and close</button>
                  <button type="button" class="point-btn" phx-click="keep_discussing">
                    Keep discussing
                  </button>
                </div>
              </form>
            <% else %>
              <form class="side-form" id="side-form" phx-submit="side_send">
                <textarea
                  id="side-input"
                  class="input-textarea"
                  name="text"
                  aria-label="Message about this point"
                  placeholder={
                    if @streaming, do: "Wait for the reply, or stop it", else: "Ask about this point…"
                  }
                  data-hold={to_string(@streaming)}
                  phx-hook="SubmitOnEnter"
                  phx-mounted={Phoenix.LiveView.JS.focus()}
                ></textarea>
                <button
                  :if={@streaming}
                  type="button"
                  class="btn-stop"
                  phx-click="side_stop"
                  aria-label="Stop the reply"
                >■</button>
                <button :if={not @streaming} type="submit" class="btn-send" aria-label="Send">↑</button>
              </form>
              <div class="side-buttons">
                <button
                  type="button"
                  class="point-btn"
                  phx-click="close_point"
                  disabled={@streaming}
                >
                  Close this point
                </button>
              </div>
            <% end %>
          </div>
      <% end %>
      """
    end

    defp conclusion_id(:drafted), do: "conclusion-drafted"
    defp conclusion_id(_state), do: "conclusion-input"
  end
end
