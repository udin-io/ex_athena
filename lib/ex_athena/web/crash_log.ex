defmodule ExAthena.Web.CrashLog do
  @moduledoc """
  Keeps typed text out of crash reports.

  When a process crashes, OTP logs the message it was handling, its state and
  the call that failed, and the reason can quote a value too (a match error
  prints the term it failed to match, a stacktrace prints the arguments). In
  the web UI any of these can be a terminal keystroke or a chat message.
  Phoenix's parameter filter does not reach these reports, so a primary
  logger filter rewrites them (issue #366):

    * the last message, state, queue and logs become `:redacted`;
    * the reason keeps the exception's module, or an error's first atom, and
      each stacktrace frame keeps its module, function, arity and location;
    * a failed `GenServer.call` reads as its reason (`:timeout`), with no request.

  An exception's own message is dropped with the rest, so a crash reads
  `RuntimeError` and where it happened. The filter covers `gen_server`,
  `gen_statem` and `Task` reports, a server's unexpected-message report and a
  plain process's crash line, and drops SASL reports. Any other report passes
  unchanged. A filter that raises is removed by the
  logger, so every step here returns a value for any input.
  """

  @filter_id :ex_athena_web_crash_log
  @sasl_filter_id :ex_athena_web_no_sasl
  @redacted_keys [:last_message, :state, :queue, :postponed, :timeouts, :log, :args]

  @doc "Installs the filter; safe to call again."
  @spec install() :: :ok
  def install do
    uninstall()
    :ok = :logger.add_primary_filter(@filter_id, {&__MODULE__.filter/2, []})

    # SASL reports (a process, supervisor or start call dump, with the mailbox
    # and start arguments) are off by default, but a project can turn them
    # on. Drop them here, since this filter reads none of their shapes.
    :ok = :logger.add_primary_filter(@sasl_filter_id, {&__MODULE__.drop_sasl/2, []})
  end

  @doc "Removes the filter. Safe when absent."
  @spec uninstall() :: :ok
  def uninstall do
    _ = :logger.remove_primary_filter(@filter_id)
    _ = :logger.remove_primary_filter(@sasl_filter_id)
    :ok
  end

  # OTP tags its SASL reports `[:otp, :sasl]`. Code that still reports
  # through `:error_logger` tags each with its type alone: the three SASL
  # report types from before OTP 21.
  @doc false
  def drop_sasl(%{meta: %{domain: [:otp, :sasl | _]}}, _extra), do: :stop

  def drop_sasl(%{meta: %{domain: [type | _]}}, _extra)
      when type in [:supervisor_report, :crash_report, :progress],
      do: :stop

  def drop_sasl(_event, _extra), do: :ignore

  @doc false
  def filter(event, extra) do
    rewrite_event(event, extra)
  rescue
    _ -> withhold(event)
  catch
    _, _ -> withhold(event)
  end

  # The logger removes a filter that raises, and every later crash would then
  # log in full. Whatever this module cannot read, it withholds.
  defp withhold(%{msg: {:report, %{label: label}}} = event) when is_tuple(label),
    do: %{event | msg: {:string, "Crash report withheld: it can quote typed text"}}

  defp withhold(event), do: event

  defp rewrite_event(
         %{msg: {:report, %{label: {:gen_server, :terminate}} = report}} = event,
         _extra
       ),
       do: put_report(event, report)

  defp rewrite_event(
         %{msg: {:report, %{label: {:gen_statem, :terminate}} = report}} = event,
         _extra
       ),
       do: put_report(event, report)

  # A crashed `Task`'s report sits one level down.
  defp rewrite_event(
         %{msg: {:report, %{label: {Task.Supervisor, :terminating}, report: inner} = report}} =
           event,
         _extra
       )
       when is_map(inner) do
    %{event | msg: {:report, %{report | report: rewrite(inner)}}}
  end

  # A server with no `handle_info/2` clause for a message logs the message.
  defp rewrite_event(
         %{msg: {:report, %{label: {GenServer, :no_handle_info}, report: inner} = report}} =
           event,
         _extra
       )
       when is_map(inner) do
    %{event | msg: {:report, %{report | report: %{inner | message: :redacted}}}}
  end

  # A plain process that crashes is reported by the emulator as a format
  # string, whose arguments hold the reason.
  defp rewrite_event(
         %{meta: %{error_logger: %{emulator: true}}, msg: {fmt, _args}} = event,
         _extra
       )
       when is_list(fmt) or is_binary(fmt) do
    %{event | msg: {:string, "Error in a process: details withheld, they can quote typed text"}}
  end

  defp rewrite_event(event, _extra), do: event

  defp put_report(event, report), do: %{event | msg: {:report, rewrite(report)}}

  defp rewrite(report) do
    report
    |> Map.new(fn
      {key, _value} when key in @redacted_keys -> {key, :redacted}
      {:reason, reason} -> {:reason, summarize(reason)}
      other -> other
    end)
  end

  # What a crash reason keeps. The reason's shape is the caller's to choose,
  # so anything this does not know becomes `:redacted`.
  defp summarize({class, reason, stack}) when class in [:error, :exit, :throw] do
    {class, head(reason), frames(stack)}
  end

  defp summarize({reason, stack}) when is_list(stack), do: {head(reason), frames(stack)}
  defp summarize(reason), do: head(reason)

  defp head(%{__exception__: true, __struct__: mod}), do: mod
  defp head(atom) when is_atom(atom), do: atom
  defp head(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0, do: head_atom(elem(tuple, 0))
  defp head(_other), do: :redacted

  defp head_atom(atom) when is_atom(atom), do: atom
  defp head_atom(_other), do: :redacted

  # Walks a list that may not be proper or hold frames.
  defp frames([{mod, fun, args, loc} | rest]) when is_list(args),
    do: [{mod, fun, arity(args, 0), loc} | frames(rest)]

  defp frames([{mod, fun, arity, loc} | rest]) when is_integer(arity),
    do: [{mod, fun, arity, loc} | frames(rest)]

  defp frames([_other | rest]), do: [:redacted | frames(rest)]
  defp frames(_end), do: []

  defp arity([_ | tail], n), do: arity(tail, n + 1)
  defp arity(_end, n), do: n
end
