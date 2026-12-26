defmodule ExAthena.Agents.Spend do
  @moduledoc """
  What a run and its sub-agents spend together, and whether a limit is reached.

  `:max_budget_usd` and `:max_input_tokens` limit a run with everything it
  starts. Each run keeps a meter in its tools' `assigns`, and a sub-agent
  inherits the meters of all the runs above it. Every model call is added once
  to each meter on that path when the call returns, so:

    * a sub-agent that is stopped or crashes has already been counted;
    * a grandchild's cost reaches the top run once, not once per level;
    * a sub-agent can spend no more than what is left above it, whatever limit
      its own options name.

  Sub-agents that run side by side share what is left. No part is set aside
  for one of them: each checks the meters before each of its turns and stops
  once a limit is reached. A turn that has started still ends, so a run can
  pass its limit by the calls of the turns then under way.

  A call whose cost the provider does not report adds its tokens and no cost,
  as it does in a run without sub-agents (see `ExAthena.Budget`).

  A mode that calls the provider without `ExAthena.Loop.Inference` adds to its
  budget only. The runs above it count that between its turns, so they miss a
  turn that is cut off.

  The meters are `:atomics`, so they need no process and outlive a run: a
  sub-run that a host's own tool leaves going can still add to them after the
  result was built. They work on one node only.
  """

  alias ExAthena.Budget

  @key :agent_spend

  # Costs are kept as whole trillionths of a dollar, because `:atomics` hold
  # integers. The cheapest models charge about a hundred-millionth per token.
  @per_usd 1_000_000_000_000

  # Rounding can leave a run's own float total this far from the meter.
  @rounding div(@per_usd, 1_000_000_000)

  @tokens [input_tokens: 1, output_tokens: 2, total_tokens: 3, reasoning_tokens: 4]
  @input 1
  @has_reasoning 5
  @cost 6
  @priced 7
  @slots 7

  @doc "Add a meter with this run's limits, in front of those it inherited."
  @spec install(map(), number() | nil, integer() | nil) :: map()
  def install(assigns, max_budget_usd, max_input_tokens) do
    meter = %{
      # What this run's budget should hold: its own calls, and what the runs
      # under it had spent at its last `settle/2`.
      settled: :atomics.new(@slots, []),
      # What the runs under it spent since then.
      unsettled: :atomics.new(@slots, []),
      max_budget_usd: max_budget_usd,
      max_input_tokens: max_input_tokens
    }

    Map.put(assigns, @key, [meter | meters(assigns)])
  end

  @doc "The assigns a tool passes to a run it starts, so that run is counted too."
  @spec carry(map() | nil) :: map()
  def carry(assigns), do: Map.take(assigns || %{}, [@key])

  @doc "Count a model call of the run itself, which its own budget already holds."
  @spec record(map() | nil, map() | nil, number() | nil) :: :ok
  def record(assigns, usage, cost_usd) do
    assigns |> meters() |> add_call(Budget.add(Budget.new(), usage, cost_usd))
  end

  @doc "Count a model call that a tool made without starting a run."
  @spec record_tool_call(map() | nil, map() | nil) :: :ok
  def record_tool_call(assigns, usage) do
    call = Budget.add(Budget.new(), usage, Budget.cost(usage))
    assigns |> meters() |> Enum.each(&add(&1.unsettled, call))
  end

  @doc """
  Bring `budget` up to date with what the runs under this one spent.

  Each amount is taken once. The budget and the meter can also differ on the
  run's own calls, and then the higher one is right: a mode that skips
  `ExAthena.Loop.Inference` adds to the budget only, and a step that fails
  after a paid call throws its budget away.
  """
  @spec settle(map() | nil, Budget.t() | nil) :: Budget.t() | nil
  def settle(_assigns, nil), do: nil

  def settle(assigns, %Budget{} = budget) do
    case meters(assigns) do
      [] ->
        budget

      [own | _] = meters ->
        add_call(meters, missing(read(own.settled), budget))
        budget = join(budget, missing(budget, read(own.settled)))

        below = take(own.unsettled)
        add(own.settled, below)
        join(budget, below)
    end
  end

  @doc "Whether this run, or one above it, has reached a limit of its own."
  @spec limit_reached?(map() | nil) :: boolean()
  def limit_reached?(assigns), do: cost_reached?(assigns) or input_reached?(assigns)

  @doc "Whether this run, or one above it, has reached its `:max_budget_usd`."
  @spec cost_reached?(map() | nil) :: boolean()
  def cost_reached?(assigns) do
    Enum.any?(meters(assigns), fn meter ->
      is_number(meter.max_budget_usd) and spent(meter, @priced) > 0 and
        spent(meter, @cost) >= to_units(meter.max_budget_usd)
    end)
  end

  @doc "Whether this run, or one above it, has reached its `:max_input_tokens`."
  @spec input_reached?(map() | nil) :: boolean()
  def input_reached?(assigns) do
    Enum.any?(meters(assigns), fn meter ->
      cap = meter.max_input_tokens
      is_integer(cap) and cap > 0 and spent(meter, @input) >= cap
    end)
  end

  defp meters(assigns), do: Map.get(assigns || %{}, @key, [])

  defp spent(meter, slot),
    do: :atomics.get(meter.settled, slot) + :atomics.get(meter.unsettled, slot)

  # The first meter is the run that made the call; the rest are above it.
  defp add_call([], _call), do: :ok

  defp add_call([own | above], call) do
    add(own.settled, call)
    Enum.each(above, &add(&1.unsettled, call))
  end

  # `@priced` goes first: `take/1` empties the cost before it reads the mark,
  # so it never takes an amount and calls it unknown.
  defp add(ref, %Budget{usage: usage, cost_usd: cost}) do
    if cost do
      :atomics.put(ref, @priced, 1)
      :atomics.add(ref, @cost, to_units(cost))
    end

    if Map.has_key?(usage, :reasoning_tokens), do: :atomics.put(ref, @has_reasoning, 1)
    for {key, slot} <- @tokens, do: :atomics.add(ref, slot, Map.get(usage, key, 0))
    :ok
  end

  defp read(ref), do: collect(ref, &:atomics.get(ref, &1))
  defp take(ref), do: collect(ref, &:atomics.exchange(ref, &1, 0))

  defp collect(ref, get) do
    units = get.(@cost)
    cost = if :atomics.get(ref, @priced) > 0, do: units / @per_usd
    usage = Map.new(@tokens, fn {key, slot} -> {key, get.(slot)} end)

    if :atomics.get(ref, @has_reasoning) > 0,
      do: %Budget{usage: usage, cost_usd: cost},
      else: %Budget{usage: Map.delete(usage, :reasoning_tokens), cost_usd: cost}
  end

  # What `full` holds and `part` does not.
  defp missing(part, full) do
    usage =
      Map.new(full.usage, fn {key, n} -> {key, max(n - Map.get(part.usage, key, 0), 0)} end)

    %Budget{usage: usage, cost_usd: missing_cost(part.cost_usd, full.cost_usd)}
  end

  defp missing_cost(_part, nil), do: nil
  defp missing_cost(nil, full), do: full

  defp missing_cost(part, full) do
    if to_units(full - part) > @rounding, do: full - part
  end

  defp join(budget, %Budget{usage: usage, cost_usd: cost}), do: Budget.add(budget, usage, cost)

  defp to_units(usd), do: round(usd * @per_usd)
end
