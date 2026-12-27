defmodule ExAthena.Chats.PointAssistant do
  @moduledoc """
  The two small model calls behind the points list.

  `find/2` lists the separate points of a long reply, and `conclusion/3` drafts
  the line that closes a point. Each is one call with no tools, so neither can
  touch a file. The person checks what comes back: they remove points they do
  not want, and they edit the line before it is saved.

  Every failure returns `{:error, reason}`, so the page can say so and let the
  person type by hand.
  """

  alias ExAthena.Loop.Terminations

  @max_points 12

  @find_prompt """
  You list the separate points of one reply, so its reader can take them one at
  a time. A point is something to understand, to check or to decide on.

  Write one line for each point, in the order the reply raises them, at most
  #{@max_points} lines, in this form and nothing else:

  short title :: exact words from the reply

  The title is 2 to 6 plain words. The exact words are 4 to 25 words in a row,
  copied from the reply without any change. Leave out greetings, summaries and
  repeats.
  """

  @conclusion_prompt """
  You are given a short discussion about one point. Write the conclusion the
  person reached, as one plain sentence of at most 20 words. Write only that
  sentence. If they reached none, write the last thing the discussion settled.
  Add nothing the discussion does not say.
  """

  @type found :: %{title: String.t(), quote: String.t()}

  @doc """
  The points in `reply`. `opts` are the run options that reach the model.
  Returns `{:error, :none}` when the model names none.
  """
  @spec find(String.t(), keyword()) :: {:ok, [found()]} | {:error, term()}
  def find(reply, opts) do
    with {:ok, text} <- ask(@find_prompt, reply, opts) do
      case text |> String.split("\n") |> Enum.flat_map(&point/1) |> Enum.take(@max_points) do
        [] -> {:error, :none}
        points -> {:ok, points}
      end
    end
  end

  defp point(line) do
    with [title, quote] <- String.split(line, "::", parts: 2),
         title when title != "" <- title |> without_list_mark() |> unwrapped(),
         quote when quote != "" <- unwrapped(quote) do
      [%{title: title, quote: quote}]
    else
      _ -> []
    end
  end

  @doc """
  A one-line conclusion for the point `quote`, from the side chat's `turns`
  (`{:user | :assistant, text}`, oldest first).
  """
  @spec conclusion(String.t(), [{:user | :assistant, String.t()}], keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def conclusion(quote, turns, opts) do
    discussion =
      Enum.map_join(turns, "\n\n", fn
        {:user, text} -> "Person: " <> text
        {:assistant, text} -> "Agent: " <> text
      end)

    body = "The point:\n#{quote}\n\nThe discussion:\n#{discussion}"

    with {:ok, text} <- ask(@conclusion_prompt, body, opts) do
      line =
        text
        |> String.split("\n", trim: true)
        |> List.last()
        |> without_list_mark()
        |> String.replace(~r/\Aconclusion:\s*/i, "")
        |> unwrapped()

      if line == "", do: {:error, :blank}, else: {:ok, line}
    end
  end

  defp without_list_mark(text), do: String.replace(text, ~r/\A\s*(?:[-*•]|\d+[.)])\s+/u, "")

  # Quotation marks and bold marks around the whole text, which models add.
  defp unwrapped(text), do: text |> String.trim() |> String.replace(~r/\A["“”*]+|["“”*]+\z/u, "")

  defp ask(system_prompt, body, opts) do
    opts =
      Keyword.merge(opts,
        tools: [],
        mcp: false,
        memory: false,
        skills: false,
        conclusions: false,
        phase: :plan,
        system_prompt: system_prompt,
        max_iterations: 1
      )

    case ExAthena.Loop.run(body, opts) do
      {:ok, %{finish_reason: reason, text: text} = result} ->
        cond do
          not Terminations.success?(reason) -> {:error, result.halted_reason || reason}
          is_binary(text) and String.trim(text) != "" -> {:ok, text}
          true -> {:error, :blank}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
