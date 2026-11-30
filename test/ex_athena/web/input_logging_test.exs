defmodule ExAthena.Web.InputLoggingTest do
  @moduledoc """
  What a person types in the web UI stays out of every log (issue #366).

  LiveView logs each event's parameters at debug level, and `mix athena.web
  --log` writes that level to a file. `Mix.Tasks.Athena.Web.configure/1` is
  what the real server runs, so the tests configure through it.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Phoenix.ConnTest

  alias ExAthena.Web.Endpoint
  alias Mix.Tasks.Athena.Web

  @endpoint Endpoint
  @secret "hunter2-ZEBRA-4711"
  # Every word of the secret, so a log that holds a piece of it fails too.
  @pieces String.split(@secret, "-")

  setup do
    saved =
      for key <- [Endpoint, ExAthena.Web.Auth, ExAthena.Web.HostGuard],
          do: {key, Application.fetch_env(:ex_athena, key)}

    saved_filter = Application.fetch_env(:phoenix, :filter_parameters)
    saved_bodies = Application.fetch_env(:ex_athena, :log_bodies)
    saved_level = Logger.level()
    on_exit(&ExAthena.Web.CrashLog.uninstall/0)

    on_exit(fn ->
      Logger.configure(level: saved_level)
      restore(:phoenix, :filter_parameters, saved_filter)
      restore(:ex_athena, :log_bodies, saved_bodies)
      for {key, value} <- saved, do: restore(:ex_athena, key, value)
    end)

    Web.configure(Web.settings!([], %{}))
    config = Application.fetch_env!(:ex_athena, Endpoint)
    Application.put_env(:ex_athena, Endpoint, Keyword.put(config, :server, false))

    Application.put_env(:ex_athena, ExAthena.Web.HostGuard,
      names: ["localhost", "www.example.com"]
    )

    case start_supervised(Endpoint) do
      {:ok, _pid} -> :ok
      {:error, {{:already_started, _pid}, _}} -> :ok
    end

    start_supervised!({Registry, keys: :unique, name: ExAthena.Web.RunRegistry})

    start_supervised!(
      {DynamicSupervisor, name: ExAthena.Web.RunSupervisor, strategy: :one_for_one}
    )

    Logger.configure(level: :debug)
    %{conn: Phoenix.ConnTest.build_conn()}
  end

  defp restore(app, key, {:ok, value}), do: Application.put_env(app, key, value)
  defp restore(app, key, :error), do: Application.delete_env(app, key)

  defp refute_secret(log) do
    for piece <- [@secret | @pieces] do
      refute log =~ piece, "the log holds #{inspect(piece)}:\n#{log}"
    end
  end

  test "keystrokes typed into the terminal are not logged, only that an event arrived",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    log =
      capture_log([level: :debug], fn ->
        render_hook(view, "term_input", %{"id" => "t1", "data" => @secret})
      end)

    assert log =~ "term_input"
    refute_secret(log)
  end

  test "text typed in the chat box is not logged, only that an event arrived", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    log =
      capture_log([level: :debug], fn ->
        render_submit(view, "send", %{"text" => "my password is #{@secret}"})
      end)

    assert log =~ "send"
    refute_secret(log)
  end

  test "a path typed into the new-chat box is not logged", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    log =
      capture_log([level: :debug], fn ->
        render_hook(view, "tab_complete", %{"path" => "/home/#{@secret}"})
      end)

    assert log =~ "tab_complete"
    refute_secret(log)
  end

  test "an API key saved in the settings form is not logged", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    log =
      capture_log([level: :debug], fn ->
        render_hook(view, "save_settings", %{"api_key" => @secret})
      end)

    assert log =~ "save_settings"
    refute_secret(log)
  end

  test "configure turns off the model provider's logging of chat text" do
    refute Application.fetch_env!(:ex_athena, :log_bodies)
  end

  defmodule Crasher do
    use GenServer
    def init(state), do: {:ok, state}
    def handle_cast({:input, data}, _state), do: raise("shell gone: #{data}")
    def handle_cast({:match, value}, _state), do: %{"t" => 1} = value
    def handle_cast({:call, other, request}, _state), do: GenServer.call(other, request, 100)
  end

  test "a crash report names neither the typed message nor the state" do
    Process.flag(:trap_exit, true)
    {:ok, pid} = GenServer.start_link(Crasher, %{typed: "state-#{@secret}"})

    log =
      capture_log([level: :debug], fn ->
        GenServer.cast(pid, {:input, "keys-#{@secret}"})
        assert_receive {:EXIT, ^pid, _}, 2_000
      end)

    assert log =~ "RuntimeError"
    refute_secret(log)
  end

  test "a crash on an event nothing handles does not print its arguments", %{conn: conn} do
    Process.flag(:trap_exit, true)
    {:ok, view, _html} = live(conn, "/")

    log =
      capture_log([level: :debug], fn ->
        catch_exit(render_hook(view, "send", %{"txt" => @secret}))
      end)

    assert log =~ "FunctionClauseError"
    refute_secret(log)
  end

  test "a GenServer that cannot match its message does not print it" do
    Process.flag(:trap_exit, true)
    {:ok, pid} = GenServer.start_link(Crasher, %{})

    log =
      capture_log([level: :debug], fn ->
        GenServer.cast(pid, {:other, "keys-#{@secret}"})
        assert_receive {:EXIT, ^pid, _}, 2_000
      end)

    assert log =~ "terminating"
    refute_secret(log)
  end

  describe "crash reports" do
    defmodule Strict do
      def only(:ok), do: :ok
    end

    defmodule Machine do
      @behaviour :gen_statem
      def callback_mode, do: :handle_event_function
      def init(arg), do: {:ok, :idle, arg}
      def handle_event(:cast, {:in, _data}, :idle, _arg), do: Strict.only(:never)
    end

    defmodule Slow do
      use GenServer
      def init(arg), do: {:ok, arg}
      def handle_call(_msg, _from, state), do: {:noreply, state}
    end

    defmodule ProbeHandler do
      def log(event, %{config: %{test: test}}), do: send(test, {:probe_event, event})
    end

    defp drain do
      receive do
        {:probe_event, _} = msg -> [msg | drain()]
      after
        0 -> []
      end
    end

    defp crash_log(fun) do
      Process.flag(:trap_exit, true)
      capture_log([level: :debug], fun)
    end

    # A crashing process logs its own report before it exits, so once it is
    # down the report has reached every handler (or a filter dropped it).
    defp await_down(pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
    end

    defmodule EmulatorHandler do
      def log(%{meta: %{error_logger: %{emulator: true}} = meta}, %{config: %{test: test}}),
        do: send(test, {:emulator_report, self(), Map.get(meta, :pid)})

      def log(_event, _config), do: :ok
    end

    # The emulator hands a plain process's crash to the logger's proxy
    # process, which logs it later. Wait for this process's report (another
    # test's crash can come first), then for the proxy to finish with it, so
    # every handler has written it. `fun` returns the pid that crashes.
    defp await_emulator_report(fun) do
      :ok =
        :logger.add_handler(:ex_athena_emulator_probe, EmulatorHandler, %{
          level: :all,
          config: %{test: self()}
        })

      try do
        pid = fun.()
        assert_receive {:emulator_report, proxy, ^pid}, 2_000
        _ = :sys.get_state(proxy)
      after
        :logger.remove_handler(:ex_athena_emulator_probe)
      end
    end

    test "a Task that cannot match its argument does not print it" do
      log =
        crash_log(fn ->
          {:ok, sup} = Task.Supervisor.start_link()

          {:ok, task} =
            Task.Supervisor.start_child(sup, fn -> Strict.only("task-#{@secret}") end)

          await_down(task)
        end)

      assert log =~ "FunctionClauseError"
      refute_secret(log)
    end

    test "a gen_statem crash does not print its message, state or arguments" do
      {:ok, pid} = :gen_statem.start_link(Machine, %{typed: "state-#{@secret}"}, [])

      log =
        crash_log(fn ->
          :gen_statem.cast(pid, {:in, "keys-#{@secret}"})
          assert_receive {:EXIT, ^pid, _}, 2_000
        end)

      assert log =~ "terminating"
      refute_secret(log)
    end

    test "a failed call does not print the request" do
      {:ok, pid} = GenServer.start_link(Slow, %{})

      log =
        crash_log(fn ->
          {:ok, caller} =
            Task.Supervisor.start_link()

          task =
            Task.Supervisor.async_nolink(caller, fn ->
              GenServer.call(pid, {:push_message, "call-#{@secret}"}, 100)
            end)

          assert_receive {:DOWN, ref, :process, _, _} when ref == task.ref, 2_000
        end)

      assert log =~ "terminating"
      refute_secret(log)
    end

    test "a match error does not print the value it failed to match" do
      {:ok, pid} = GenServer.start_link(Crasher, %{})

      log =
        crash_log(fn ->
          GenServer.cast(pid, {:match, %{"t" => @secret}})
          assert_receive {:EXIT, ^pid, _}, 2_000
        end)

      assert log =~ ":badmatch"
      refute_secret(log)
    end

    test "a server that dies on a failed call does not print the request" do
      {:ok, slow} = GenServer.start_link(Slow, %{})
      {:ok, pid} = GenServer.start_link(Crasher, %{})

      log =
        crash_log(fn ->
          GenServer.cast(pid, {:call, slow, {:push_message, "call-#{@secret}"}})
          assert_receive {:EXIT, ^pid, _}, 2_000
        end)

      assert log =~ "terminating"
      assert log =~ "GenServer"
      refute_secret(log)
    end

    test "a message a server does not expect is not printed" do
      {:ok, pid} = GenServer.start_link(Crasher, %{})

      log =
        crash_log(fn ->
          send(pid, {:output, "stray-#{@secret}"})
          # The server handles the stray message before this request.
          _ = :sys.get_state(pid)
        end)

      assert log =~ "unexpected message"
      refute_secret(log)
    end

    test "a plain process that crashes does not print its reason" do
      log =
        crash_log(fn ->
          await_emulator_report(fn -> spawn(fn -> raise "plain-#{@secret}" end) end)
        end)

      assert log =~ "Error in a process"
      refute_secret(log)
    end

    test "a stacktrace with an improper argument list keeps the filter installed" do
      {:ok, pid} = GenServer.start_link(Slow, %{})
      reason = {%RuntimeError{message: "msg-#{@secret}"}, [{Strict, :only, [@secret | 2], []}]}

      log =
        crash_log(fn ->
          GenServer.stop(pid, reason)
          assert_receive {:EXIT, ^pid, _}, 2_000
        end)

      assert log =~ "RuntimeError"
      refute log =~ "withheld"
      refute_secret(log)

      assert Enum.any?(
               :logger.get_primary_config().filters,
               &match?({:ex_athena_web_crash_log, _}, &1)
             )
    end

    test "a Task started with a function and arguments does not print the arguments" do
      log =
        crash_log(fn ->
          {:ok, sup} = Task.Supervisor.start_link()
          {:ok, task} = Task.Supervisor.start_child(sup, Strict, :only, ["task-#{@secret}"])
          await_down(task)
        end)

      assert log =~ "terminating"
      refute_secret(log)
    end

    # Elixir drops SASL reports unless a project sets `handle_sasl_reports:
    # true`. Turn that on in place, so the translator keeps its spot after
    # the crash filter, and check that the crash filter drops them itself.
    defp handle_sasl_reports do
      filters = :logger.get_primary_config().filters
      on_exit(fn -> :logger.set_primary_config(:filters, filters) end)

      :ok =
        :logger.set_primary_config(
          :filters,
          Enum.map(filters, fn
            {:logger_translator, {fun, config}} ->
              {:logger_translator, {fun, %{config | sasl: true}}}

            other ->
              other
          end)
        )
    end

    test "SASL reports never reach a handler, even with SASL reports turned on" do
      test = self()
      handler = :ex_athena_probe_handler

      :ok =
        :logger.add_handler(handler, __MODULE__.ProbeHandler, %{
          level: :all,
          config: %{test: test}
        })

      on_exit(fn -> :logger.remove_handler(handler) end)
      handle_sasl_reports()
      Process.flag(:trap_exit, true)

      # A supervisor's progress and child reports quote the child's start
      # arguments; proc_lib's crash report quotes the mailbox and state.
      child = %{
        id: :typed,
        start: {GenServer, :start_link, [Crasher, %{typed: "start-#{@secret}"}]},
        restart: :temporary
      }

      {:ok, sup} = Supervisor.start_link([child], strategy: :one_for_one)
      [{:typed, pid, _, _}] = Supervisor.which_children(sup)
      ref = Process.monitor(pid)
      GenServer.cast(pid, {:input, "keys-#{@secret}"})
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
      # The supervisor logs its child report once it handles the exit.
      _ = :sys.get_state(sup)
      # proc_lib logs its crash report in the crashing process, before it exits.
      await_down(:proc_lib.spawn(fn -> raise "sasl-#{@secret}" end))

      # Older code still reports through `:error_logger`, tagged by type. Each
      # call logs in this process, so its event has run every filter on return.
      :error_logger.error_report(:supervisor_report, [{:args, "legacy-#{@secret}"}])
      :error_logger.error_report(:crash_report, [{:args, "legacy-#{@secret}"}])
      :error_logger.info_report(:progress, [{:args, "legacy-#{@secret}"}])

      events = for {:probe_event, event} <- drain(), do: event
      assert Enum.any?(events, &match?(%{meta: %{domain: [:otp | _]}}, &1))
      refute_secret(inspect(events, limit: :infinity, printable_limit: :infinity))
    end

    test "the SASL filter passes any other event, malformed ones included" do
      for event <- [
            %{meta: %{domain: [:otp]}, msg: {:string, "x"}},
            %{meta: %{domain: :otp}},
            %{meta: %{domain: [:otp | :sasl]}},
            %{meta: %{domain: []}},
            %{meta: %{}},
            %{meta: :bad},
            %{},
            :bad
          ] do
        assert ExAthena.Web.CrashLog.drop_sasl(event, []) == :ignore
      end
    end

    test "a reason of an unexpected shape keeps the filter installed" do
      {:ok, pid} = GenServer.start_link(Slow, %{})

      log =
        crash_log(fn ->
          GenServer.stop(pid, {:bad, [1 | 2], @secret})
          assert_receive {:EXIT, ^pid, _}, 2_000
        end)

      refute_secret(log)

      assert Enum.any?(:logger.get_primary_config() |> Map.get(:filters), fn {id, _} ->
               id == :ex_athena_web_crash_log
             end)
    end
  end

  @tag :tmp_dir
  test "the --log file holds no typed text either", %{conn: conn, tmp_dir: dir} do
    path = ExAthena.LogFile.attach!(Path.join(dir, "phoenix_output.log"))
    on_exit(&ExAthena.LogFile.detach/0)
    {:ok, view, _html} = live(conn, "/")

    render_hook(view, "term_input", %{"id" => "t1", "data" => @secret})
    Logger.flush()
    ExAthena.LogFile.detach()

    log = File.read!(path)
    assert log =~ "term_input"
    refute_secret(log)
  end

  test "the terminal still carries what you type to the shell and back", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    render_hook(view, "term_new", %{})
    assert [%{id: id}] = :sys.get_state(view.pid).socket.assigns.terminals

    render_hook(view, "term_input", %{"id" => id, "data" => "echo still-works-#{@secret}\n"})

    assert collect_output(id, "still-works-#{@secret}")
  end

  # The shell's output arrives as several pushes; read them until one holds `needle`.
  defp collect_output(id, needle, acc \\ "") do
    if String.contains?(acc, needle) do
      true
    else
      receive do
        {_ref, {:push_event, "term_out", %{id: ^id, b64: b64}}} ->
          collect_output(id, needle, acc <> Base.decode64!(b64))
      after
        5_000 -> false
      end
    end
  end
end
