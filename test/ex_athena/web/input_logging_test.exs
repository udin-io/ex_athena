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
    saved_level = Logger.level()

    on_exit(fn ->
      Logger.configure(level: saved_level)
      restore(:phoenix, :filter_parameters, saved_filter)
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
