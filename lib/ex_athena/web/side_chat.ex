defmodule ExAthena.Web.SideChat do
  @moduledoc """
  A side chat: a short discussion of one point (`ExAthena.Chats.Point`), beside
  the chat the point came from.

  It is a saved chat of its own, so `ExAthena.Web.RunServer` runs it beside the
  main chat, and it goes on through a page reload. Its record names the main
  chat as its parent, which keeps it out of the chat list. It starts as a copy
  of the conversation up to and including the reply the point came from. The
  copy is made from the page's own history, not with `ExAthena.Chats.fork/2`,
  because a fork waits for the main chat's running reply to end.

  A side chat only reads: it runs at the Read only level, and it holds no tool
  that writes a file, runs a command or sends a helper. Reading from the web
  asks the person first, as it does in the main chat.
  """

  alias ExAthena.Chats
  alias ExAthena.Chats.Point
  alias ExAthena.Messages
  alias ExAthena.Tools
  alias ExAthena.Web.RunOptions
  alias ExAthena.Web.RunServer
  alias ExAthena.Web.Sessions

  @tools [
    Tools.Read,
    Tools.ReadSummary,
    Tools.Glob,
    Tools.Grep,
    Tools.UsageRules,
    Tools.WebFetch,
    Tools.WebSearch
  ]

  @doc """
  Open the side chat of `point`, starting one when it has none, and mark the
  point as being discussed.

  `from` holds the main chat's `:id`, `:provider`, `:model` and `:cwd`, and
  `:history`, the messages up to and including the reply. A side chat that
  exists keeps its own history and moves to the main chat's current model.
  """
  @spec open(Point.t(), map()) :: {:ok, Point.t()} | {:error, term()}
  def open(%Point{} = point, from) do
    with {:ok, side_chat} <- existing(point, from) || start(point, from) do
      Point.discuss(from.id, point.id, side_chat)
    end
  end

  defp existing(%Point{side_chat: nil}, _from), do: nil

  defp existing(%Point{side_chat: id}, from) do
    case Sessions.load(id) do
      {:ok, data} -> with :ok <- follow_model(data, from), do: {:ok, id}
      # The cleanup removes a chat nobody touched for a month.
      _ -> nil
    end
  end

  defp follow_model(data, from) do
    cond do
      {data.provider, data.model} == {from.provider, from.model} -> :ok
      RunServer.running?(data.id) -> :ok
      # The resume id belongs to the previous provider's conversation.
      true -> Sessions.save(%{data | provider: from.provider, model: from.model} |> no_resume())
    end
  end

  defp no_resume(data), do: Map.put(data, :provider_session_id, nil)

  defp start(point, from) do
    title = "Side chat: " <> Point.label(point)

    data = %{
      title: title,
      cwd: from.cwd,
      provider: from.provider,
      model: from.model,
      permission: "read_only",
      created_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now(),
      display_messages: [],
      ex_messages: from.history,
      provider_session_id: nil,
      tool_uis: %{},
      details_stream: [],
      orchestrator: nil
    }

    with {:ok, %{id: id}} <-
           Chats.create(%{
             title: title,
             cwd: from.cwd,
             permission: :read_only,
             parent: %{chat: from.id, step: point.step}
           }),
         :ok <- Sessions.save(Map.put(data, :id, id)) do
      {:ok, id}
    end
  end

  @doc "A side chat as the page draws it. Its messages are the discussion alone."
  @spec load(Chats.id()) :: {:ok, map()} | {:error, term()}
  def load(id), do: Sessions.load(id)

  @doc """
  Send `text` in side chat `id`. The calling process gets the run's messages
  (see `ExAthena.Web.RunServer`). Returns the chat with the message added.
  """
  @spec send_message(Chats.id(), Point.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def send_message(id, %Point{} = point, text) do
    with false <- RunServer.running?(id) && {:error, :busy},
         {:ok, data} <- load(id),
         data = with_message(data, text),
         :ok <- Sessions.save(data),
         {:ok, _pid} <- run(data, point) do
      {:ok, data}
    end
  end

  defp with_message(data, text) do
    message = %{
      id: Chats.new_id(),
      role: :user,
      text: text,
      images: [],
      tool_events: [],
      status: nil
    }

    %{
      data
      | display_messages: data.display_messages ++ [message],
        ex_messages: data.ex_messages ++ [Messages.user(text)]
    }
  end

  defp run(data, point) do
    reply_id = Chats.new_id()

    options =
      RunOptions.build(
        data,
        [
          messages: data.ex_messages,
          session_id: data.id,
          system_prompt: brief(point),
          tools: @tools,
          mcp: false,
          skills: false,
          # The closing line each main-chat turn ends with is noise in a short talk.
          conclusions: false
        ] ++ RunOptions.resume(data[:provider_session_id])
      )

    RunServer.start_run(data.id, %{
      run_opts: options,
      assistant_msg_id: reply_id,
      run_sid: "#{data.id}-run-#{reply_id}",
      subscriber: self(),
      permission: :read_only
    })
  end

  defp brief(point) do
    """
    This is a side chat about one point from your last reply above. The person
    opened it to take that point slowly, on its own.

    The point, as they selected it:
    <point>
    #{point.quote}
    </point>

    - Stay on this point. Leave the reply's other points for later.
    - Be brief: a few short sentences in plain words. Answer the question, then stop.
    - You can read files here. You cannot change any, so do not offer to.
    - The main chat hears only the conclusion the person writes when they close
      this one.
    """
  end

  @doc "The options for a small model call beside side chat `data` or the main chat."
  @spec small_call(map()) :: keyword()
  def small_call(picked), do: RunOptions.build(picked, timeout_ms: 10 * 60 * 1000)

  @doc "Stop a side chat's run and wait for it to stop."
  @spec stop(Chats.id()) :: :ok
  def stop(id) do
    _ = RunServer.stop_run(id)
    # A call after the stop returns only once the stop is done, so nothing is
    # saved after a delete.
    _ = RunServer.running?(id)
    :ok
  end

  @doc "Stop and delete the side chat of `point`, if it has one."
  @spec delete(Chats.id(), Point.t()) :: :ok
  def delete(main_chat, %Point{side_chat: id}) when is_binary(id) do
    with {:ok, %{parent: %{chat: ^main_chat}}} <- Chats.load(id) do
      stop(id)
      _ = Sessions.delete(id)
    end

    :ok
  end

  def delete(_main_chat, _point), do: :ok

  @doc "What a person reads when a model call failed."
  @spec failure_text(term()) :: String.t()
  def failure_text(%{message: message}) when is_binary(message) and message != "", do: message
  def failure_text(reason) when is_binary(reason), do: reason
  def failure_text(_reason), do: "Check the provider and the model on the left, then try again."
end
