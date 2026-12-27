defmodule ExAthena.Chats.Point do
  @moduledoc """
  One thing in a reply the person wants to come back to.

  A long reply raises many things at once. A point keeps one of them: the words
  it came from, where they stand, and how far the person got with it.

    * `:open` — kept for later.
    * `:discussing` — its side chat was opened.
    * `:done` — closed with a one-line `conclusion`.
    * `:skipped` — set aside.

  Points are saved in the chat's own record (`ExAthena.Chats.points/1`), so
  they are there after a reload and go when the chat is deleted.

  ## Where a point came from

  `message` is the reply's id on the page and `step` is its id in the saved
  record. The page's ids change when it rebuilds a chat from the record, and it
  then uses the record's own. `quote` holds the words as the page showed them,
  and `occurrence` counts from 0 which repeat of those words it is. A reply that
  left the chat leaves its points in the list, with their quote.

  ## Telling the agent

  `with_decisions/2` puts conclusions in front of the person's next message.
  Nothing is sent before that, and no run starts because of a conclusion.
  """

  alias ExAthena.Chats

  @statuses [:open, :discussing, :done, :skipped]

  @max_quote 4_000
  @max_title 80
  @max_conclusion 300
  # The agent has the whole reply in its history; this only names the place.
  @quote_in_decision 200

  @enforce_keys [:id, :message, :quote]
  defstruct [
    :id,
    :message,
    :step,
    :quote,
    :title,
    :conclusion,
    :side_chat,
    occurrence: 0,
    status: :open
  ]

  @type status :: :open | :discussing | :done | :skipped
  @type t :: %__MODULE__{
          id: String.t(),
          message: String.t(),
          step: String.t() | nil,
          quote: String.t(),
          title: String.t() | nil,
          conclusion: String.t() | nil,
          side_chat: Chats.id() | nil,
          occurrence: non_neg_integer(),
          status: status()
        }

  @doc "The points of `chat`, oldest first; none for a chat that is not saved."
  @spec list(Chats.id()) :: [t()]
  def list(chat) do
    case Chats.points(chat) do
      {:ok, points} -> Enum.flat_map(points, &from_saved/1)
      _ -> []
    end
  end

  @doc "One point of `chat`."
  @spec fetch(Chats.id(), String.t()) :: {:ok, t()} | {:error, :not_found}
  def fetch(chat, id) do
    case Enum.find(list(chat), &(&1.id == id)) do
      nil -> {:error, :not_found}
      point -> {:ok, point}
    end
  end

  @doc """
  Keep a point. `attrs` takes `:message` and `:quote`, and optionally `:step`,
  `:occurrence` and `:title`.

  The same words of the same reply are one point: keeping them again returns
  the one already there. Returns `{:error, :blank}` for no words and
  `{:error, :too_long}` past #{@max_quote} characters.
  """
  @spec add(Chats.id(), map()) :: {:ok, t()} | {:error, term()}
  def add(chat, %{message: message, quote: quote} = attrs)
      when is_binary(message) and is_binary(quote) do
    quote = String.trim(quote)

    cond do
      quote == "" ->
        {:error, :blank}

      String.length(quote) > @max_quote ->
        {:error, :too_long}

      true ->
        Chats.update_points(chat, fn saved ->
          keep(Enum.flat_map(saved, &from_saved/1), %{attrs | quote: quote})
        end)
    end
  end

  defp keep(points, attrs) do
    occurrence = Map.get(attrs, :occurrence, 0)

    step = Map.get(attrs, :step)

    # A page rebuilt from the record gives the same reply another id.
    same? = fn point ->
      (point.message == attrs.message or (step != nil and point.step == step)) and
        point.occurrence == occurrence and one_line(point.quote) == one_line(attrs.quote)
    end

    case Enum.find(points, same?) do
      nil ->
        point = %__MODULE__{
          id: Chats.new_id(),
          message: attrs.message,
          step: step,
          quote: attrs.quote,
          title: attrs |> Map.get(:title) |> short(@max_title),
          occurrence: occurrence
        }

        {:ok, [to_saved(point)], point}

      point ->
        {:ok, [], point}
    end
  end

  @doc "Mark a point as being discussed in `side_chat`."
  @spec discuss(Chats.id(), String.t(), Chats.id()) :: {:ok, t()} | {:error, term()}
  def discuss(chat, id, side_chat),
    do: change(chat, id, &%{&1 | status: :discussing, side_chat: side_chat, conclusion: nil})

  @doc """
  Close a point with a one-line conclusion. Line breaks become spaces, and
  anything past #{@max_conclusion} characters is cut. A blank one is refused.
  """
  @spec conclude(Chats.id(), String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def conclude(chat, id, conclusion) do
    case short(conclusion, @max_conclusion) do
      nil -> {:error, :blank}
      line -> change(chat, id, &%{&1 | status: :done, conclusion: line})
    end
  end

  @doc "Set a point aside."
  @spec skip(Chats.id(), String.t()) :: {:ok, t()} | {:error, term()}
  def skip(chat, id), do: change(chat, id, &%{&1 | status: :skipped, conclusion: nil})

  @doc "Put a closed or skipped point back on the list."
  @spec reopen(Chats.id(), String.t()) :: {:ok, t()} | {:error, term()}
  def reopen(chat, id) do
    change(chat, id, fn point ->
      %{point | status: if(point.side_chat, do: :discussing, else: :open), conclusion: nil}
    end)
  end

  @doc "Take a point off the list. Returns the point as it was."
  @spec remove(Chats.id(), String.t()) :: {:ok, t()} | {:error, term()}
  def remove(chat, id) do
    update(chat, id, fn point -> {%{"id" => point.id, "removed" => true}, point} end)
  end

  @doc "What the list calls a point: its title, or its words on one line."
  @spec label(t()) :: String.t()
  def label(%__MODULE__{title: title}) when is_binary(title), do: title
  def label(%__MODULE__{quote: quote}), do: one_line(quote)

  # ── What the main agent is told ───────────────────────────────────

  @doc """
  The conclusions of `points` the agent has not been told.

  `history` is the messages the agent will read, and `shown` the ones on the
  page, where `:sent` is the text that went to the agent. A conclusion counts as
  told while a message holding it is in either, so
  a rewind past that message makes it due again. The page is read too because a
  compaction can rewrite the history, and because a message waiting for a run
  to take it is not in the history yet.
  """
  @spec untold([t()], [map()], [map()]) :: [t()]
  def untold(points, history, shown) do
    closed = Enum.filter(points, &(&1.status == :done and is_binary(&1.conclusion)))

    if closed == [] do
      []
    else
      told =
        for(%{role: :user} = message <- history, do: text(message.content)) ++
          for %{sent: sent} <- shown, do: sent

      Enum.reject(closed, fn point ->
        Enum.any?(told, &String.contains?(&1, decision_line(point)))
      end)
    end
  end

  @doc "`text` with the conclusions of `points` in front, for the agent to read."
  @spec with_decisions(String.t(), [t()]) :: String.t()
  def with_decisions(text, []), do: text

  def with_decisions(text, points) do
    String.trim_trailing("""
    <decisions>
    I settled these points from your earlier replies in side chats. Work with them.
    #{Enum.map_join(points, "\n", &decision_line/1)}
    </decisions>

    #{text}
    """)
  end

  @doc "The text the person typed, from a message `with_decisions/2` built."
  @spec without_decisions(String.t()) :: String.t()
  def without_decisions(text),
    do: String.replace(text, ~r/\A<decisions>\n.*?\n<\/decisions>\n\n/s, "")

  @doc """
  The conclusions in a message `with_decisions/2` built, as `{quote, conclusion}`,
  for a page that has only the saved message to draw from.
  """
  @spec decisions_in(String.t()) :: [{String.t(), String.t()}]
  def decisions_in(text) do
    if without_decisions(text) == text do
      []
    else
      block = text |> String.split("\n</decisions>\n", parts: 2) |> hd()

      for [_, quote, conclusion] <- Regex.scan(~r/^- On "(.*?)": (.*)$/m, block),
          do: {quote, conclusion}
    end
  end

  defp decision_line(point) do
    quote = point.quote |> one_line() |> cut(@quote_in_decision)
    ~s(- On "#{quote}": #{point.conclusion})
  end

  defp text(content) when is_binary(content), do: content

  defp text(parts) when is_list(parts) do
    Enum.map_join(parts, "\n", fn
      %{text: text} when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp text(_content), do: ""

  # ── Saving ────────────────────────────────────────────────────────

  defp change(chat, id, fun) do
    update(chat, id, fn point ->
      changed = fun.(point)
      {to_saved(changed), changed}
    end)
  end

  defp update(chat, id, fun) do
    Chats.update_points(chat, fn saved ->
      case saved |> Enum.flat_map(&from_saved/1) |> Enum.find(&(&1.id == id)) do
        nil ->
          {:error, :not_found}

        point ->
          {line, value} = fun.(point)
          {:ok, [line], value}
      end
    end)
  end

  # Plain JSON with string keys, so a front end that never loaded this module
  # reads and copies a point all the same.
  defp to_saved(%__MODULE__{} = point) do
    for {key, value} <- Map.from_struct(point), value != nil, into: %{} do
      {Atom.to_string(key), if(key == :status, do: Atom.to_string(value), else: value)}
    end
  end

  # A line this version cannot read is left out rather than crashing the page.
  defp from_saved(%{"id" => id, "message" => message, "quote" => quote} = saved)
       when is_binary(message) and is_binary(quote) do
    [
      %__MODULE__{
        id: id,
        message: message,
        step: string(saved["step"]),
        quote: quote,
        title: string(saved["title"]),
        conclusion: string(saved["conclusion"]),
        side_chat: string(saved["side_chat"]),
        occurrence: count(saved["occurrence"]),
        status: Enum.find(@statuses, :open, &(Atom.to_string(&1) == saved["status"]))
      }
    ]
  end

  defp from_saved(_saved), do: []

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(_value), do: 0

  defp short(text, max) when is_binary(text) do
    case text |> one_line() |> cut(max) do
      "" -> nil
      line -> line
    end
  end

  defp short(_text, _max), do: nil

  defp cut(text, max) do
    if String.length(text) > max,
      do: String.trim_trailing(String.slice(text, 0, max - 1)) <> "…",
      else: text
  end

  defp one_line(text), do: text |> String.split() |> Enum.join(" ")
end
