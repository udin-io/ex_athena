if ExAthena.Web.Packages.installed?() do
  defmodule ExAthena.Web.Live.ChatPoints do
    @moduledoc """
    The points list on the main chat's page: keeping a point from a selection,
    finding the points of a long reply, opening a side chat and closing it.

    `on_mount/4` hooks this onto `ExAthena.Web.Live.ChatLive`, which then only
    draws `@points`. The saved chat holds the points (`ExAthena.Chats.Point`);
    `@points` is this page's copy, read again after each change, and it names the
    chat it belongs to, so a page that moved to another chat never shows them.

    Every event names a reply or a point by id. Each id is looked up in the open
    chat, and one that is not there changes nothing.
    """

    import Phoenix.Component, only: [assign: 2]

    import Phoenix.LiveView,
      only: [attach_hook: 4, cancel_async: 2, connected?: 1, push_event: 3, start_async: 3]

    alias ExAthena.Chats.{Point, PointAssistant}
    alias ExAthena.Web.{Markdown, Sessions, SideChat}

    # Shorter than this, a reply is quicker to read than to split.
    @long_reply 600

    @empty %{
      chat: nil,
      list: [],
      # The point whose side chat fills the panel.
      open: nil,
      # The point last clicked, and whether its words were found in the chat.
      selected: nil,
      lost: false,
      # The reply being searched for points.
      finding: nil,
      error: nil
    }

    @doc "Hook the points list's events onto the page."
    def on_mount(:default, _params, _session, socket) do
      {:cont,
       socket
       |> attach_hook(:points, :handle_event, &on_event/3)
       |> attach_hook(:points, :handle_info, &on_info/2)
       |> attach_hook(:points, :handle_async, &on_async/3)}
    end

    @doc "The points state before a chat is read."
    @spec empty() :: map()
    def empty, do: @empty

    @doc "The points state to draw for `chat`: empty while it belongs to another."
    @spec for_chat(map(), String.t()) :: map()
    def for_chat(%{chat: chat} = points, chat), do: points
    def for_chat(_points, _chat), do: @empty

    @doc "Whether a reply is long enough to offer finding its points."
    @spec long?(String.t()) :: boolean()
    def long?(text), do: String.length(text) >= @long_reply

    @doc """
    A reply's text as the chat draws it: its text segments when the turn also
    used tools, or the whole message.
    """
    @spec reply_text(map(), [map()]) :: String.t()
    def reply_text(message, details_stream) do
      segments =
        for %{type: :assistant_text, message_id: id, payload: %{text: text}} <- details_stream,
            id == message.id,
            do: text

      if segments == [], do: message.text, else: segments |> Enum.reverse() |> Enum.join("\n\n")
    end

    @doc """
    The person's `text` with the conclusions the agent has not been told in front
    of it. Returns the text to send, and what to add to the message on the page.
    """
    @spec with_decisions(Phoenix.LiveView.Socket.t(), String.t()) :: {String.t(), map()}
    def with_decisions(socket, text) do
      a = socket.assigns

      case a.session_id |> Point.list() |> Point.untold(a.ex_messages, a.messages) do
        [] ->
          {text, %{}}

        points ->
          sent = Point.with_decisions(text, points)
          decisions = Enum.map(points, &%{label: Point.label(&1), conclusion: &1.conclusion})
          {sent, %{decisions: decisions, sent: sent}}
      end
    end

    @doc "Read the open chat's points, unless this page holds them already."
    @spec load(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
    def load(socket) do
      %{session_id: chat, points: points} = socket.assigns

      if connected?(socket) and points.chat != chat,
        do: assign(socket, points: %{@empty | chat: chat, list: Point.list(chat)}),
        else: socket
    end

    # ── Hooks ────────────────────────────────────────────────────────

    defp on_event("point_save", params, socket) do
      case keep(socket, params) do
        {:ok, point} -> {:halt, %{saved: true}, socket |> reload() |> put(selected: point.id)}
        {:error, text} -> {:halt, %{error: text}, socket}
      end
    end

    defp on_event("point_discuss", params, socket) do
      case keep(socket, params) do
        {:ok, point} -> {:halt, %{saved: true}, socket |> reload() |> open(point)}
        {:error, text} -> {:halt, %{error: text}, socket}
      end
    end

    defp on_event("point_open", params, socket),
      do: with_point(socket, params, &open(socket, &1))

    defp on_event("point_back", _params, socket),
      do: {:halt, socket |> put(open: nil) |> reload()}

    defp on_event("point_show", params, socket) do
      with_point(socket, params, fn point ->
        socket
        |> put(selected: point.id, lost: false)
        |> push_event("point-show", %{
          id: point.id,
          replies: Enum.filter([point.message, point.step], & &1),
          quote: point.quote,
          occurrence: point.occurrence
        })
      end)
    end

    # The browser looked for the words and they are not in the chat any more.
    defp on_event("point_lost", params, socket) do
      with_point(socket, params, fn point ->
        if points(socket).selected == point.id, do: put(socket, lost: true), else: socket
      end)
    end

    defp on_event("point_skip", params, socket), do: change(socket, params, &Point.skip/2)
    defp on_event("point_reopen", params, socket), do: change(socket, params, &Point.reopen/2)

    defp on_event("point_remove", params, socket) do
      change(socket, params, fn chat, id ->
        with {:ok, point} <- Point.remove(chat, id), do: SideChat.delete(chat, point)
      end)
    end

    defp on_event("points_find", params, socket) do
      message = reply(socket, params["msg_id"])

      if is_nil(message) or points(socket).finding != nil,
        do: {:halt, socket},
        else: {:halt, find(socket, message)}
    end

    defp on_event("points_find_cancel", _params, socket),
      do: {:halt, socket |> cancel_async(:find_points) |> put(finding: nil)}

    defp on_event(_event, _params, socket), do: {:cont, socket}

    defp on_info({:point_closed, chat}, socket) do
      if chat == socket.assigns.session_id,
        do: {:halt, socket |> put(open: nil) |> reload()},
        else: {:halt, socket}
    end

    defp on_info(_message, socket), do: {:cont, socket}

    # A search the person left behind by opening another chat saved its points
    # there and has nothing to say here.
    defp on_async(:find_points, {:ok, {chat, message, result}}, socket) do
      if points(socket).finding == message and socket.assigns.session_id == chat,
        do: {:halt, socket |> put(finding: nil, error: find_error(result)) |> reload()},
        else: {:halt, socket}
    end

    defp on_async(:find_points, {:exit, _reason}, socket) do
      if points(socket).finding,
        do: {:halt, put(socket, finding: nil, error: find_error({:error, nil}))},
        else: {:halt, socket}
    end

    defp on_async(_name, _result, socket), do: {:cont, socket}

    # ── Keeping a point ──────────────────────────────────────────────

    defp keep(socket, %{"msg_id" => id, "quote" => quote} = params) when is_binary(quote) do
      case reply(socket, id) do
        nil ->
          {:error, "Select text inside one finished reply."}

        message ->
          attrs = %{
            message: message.id,
            step: step(socket, message),
            quote: quote,
            occurrence: occurrence(params["occurrence"])
          }

          with {:error, reason} <- Point.add(socket.assigns.session_id, attrs),
               do: {:error, keep_error(reason)}
      end
    end

    defp keep(_socket, _params), do: {:error, "Select text inside one finished reply."}

    defp keep_error(:blank), do: "Select some text first."
    defp keep_error(:too_long), do: "That is too long. Select a shorter piece."
    defp keep_error(_reason), do: "The point could not be saved. Try again."

    defp occurrence(n) when is_integer(n) and n in 0..10_000, do: n
    defp occurrence(_other), do: 0

    # A reply of this chat that has ended: a running one has no saved step yet.
    defp reply(socket, id) do
      a = socket.assigns

      Enum.find(a.messages, fn message ->
        message.id == id and message.role == :assistant and
          not (a.streaming and id == a.pending_assistant_msg_id)
      end)
    end

    defp step(socket, message) do
      case Sessions.record_step(
             socket.assigns.session_id,
             Map.get(message, :ex_snapshot) || []
           ) do
        {:ok, step} -> step
        :none -> nil
      end
    end

    # ── Side chats ───────────────────────────────────────────────────

    defp open(socket, point) do
      a = socket.assigns

      from = %{
        id: a.session_id,
        provider: a.provider,
        model: a.model,
        cwd: a.cwd,
        history: history(a, point)
      }

      case SideChat.open(point, from) do
        {:ok, point} ->
          socket
          |> assign(details_tab: :points, show_details: true)
          |> put(open: point.id, selected: point.id, lost: false)
          |> reload()

        {:error, _reason} ->
          socket
          |> assign(details_tab: :points, show_details: true)
          |> put(error: "The side chat could not be opened. Try again.")
      end
    end

    # The conversation up to and including the reply. A reply that left the chat
    # (a rewind) leaves the conversation as it stands.
    defp history(a, point) do
      case Enum.find(a.messages, &(&1.id in [point.message, point.step])) do
        nil ->
          a.ex_messages

        message ->
          messages = Map.get(message, :ex_snapshot) || a.ex_messages
          with_stopped_reply(messages, message.text)
      end
    end

    # A stopped reply is on the page but not in its own history.
    defp with_stopped_reply(messages, text) do
      case List.last(messages) do
        %{role: :user} when text not in [nil, ""] ->
          messages ++ [ExAthena.Messages.assistant(text)]

        _ ->
          messages
      end
    end

    # ── Finding points ───────────────────────────────────────────────

    defp find(socket, message) do
      a = socket.assigns
      chat = a.session_id
      text = reply_text(message, a.details_stream)
      step = step(socket, message)
      options = SideChat.small_call(%{provider: a.provider, model: a.model, cwd: a.cwd})
      id = message.id

      socket
      |> assign(details_tab: :points, show_details: true)
      |> put(finding: id, open: nil)
      |> start_async(:find_points, fn ->
        result =
          with {:ok, found} <- PointAssistant.find(text, options),
               do: keep_found(chat, %{message: id, step: step}, found, text)

        {chat, id, result}
      end)
    end

    # Saved here, not on the page, so a search that ends after the person moved
    # to another chat still lands in its own.
    defp keep_found(chat, from, found, text) do
      page_text = text |> Markdown.to_text() |> one_line()

      Enum.reduce_while(found, :ok, fn %{title: title, quote: quote}, :ok ->
        quote = quote |> Markdown.to_text() |> one_line()

        # Words the reply does not hold are not shown as a quote from it.
        quote = if String.contains?(page_text, quote), do: quote, else: title

        case Point.add(chat, Map.merge(from, %{title: title, quote: quote})) do
          {:ok, _point} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end

    defp find_error(:ok), do: nil

    defp find_error({:error, :none}),
      do: "The agent named no separate points in this reply. Select text to keep one yourself."

    defp find_error({:error, reason}) do
      "The points could not be found. " <>
        SideChat.failure_text(reason) <> " You can also select text to keep a point yourself."
    end

    # ── State ────────────────────────────────────────────────────────

    defp points(socket), do: for_chat(socket.assigns.points, socket.assigns.session_id)

    defp put(socket, changes) do
      points = %{points(socket) | chat: socket.assigns.session_id, error: nil}
      assign(socket, points: Map.merge(points, Map.new(changes)))
    end

    defp reload(socket) do
      points = %{points(socket) | chat: socket.assigns.session_id}
      assign(socket, points: %{points | list: Point.list(socket.assigns.session_id)})
    end

    defp with_point(socket, %{"id" => id}, fun) when is_binary(id) do
      case Point.fetch(socket.assigns.session_id, id) do
        {:ok, point} -> {:halt, fun.(point)}
        {:error, :not_found} -> {:halt, reload(socket)}
      end
    end

    defp with_point(socket, _params, _fun), do: {:halt, socket}

    defp change(socket, params, fun) do
      with_point(socket, params, fn point ->
        case fun.(socket.assigns.session_id, point.id) do
          {:error, _reason} -> put(socket, error: "The change could not be saved. Try again.")
          _ -> socket |> put([]) |> reload()
        end
      end)
    end

    defp one_line(text), do: text |> String.split() |> Enum.join(" ")
  end
end
