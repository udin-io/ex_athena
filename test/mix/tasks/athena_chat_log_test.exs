defmodule Mix.Tasks.Athena.ChatLogTest do
  @moduledoc """
  Issue 368: `mix athena.chat --log` writes a log file that holds no chat
  text. The model provider logs each message at debug level, and the file
  keeps that level, so the task turns that off when `--log` is given.
  """
  # Not async: it attaches a global logger handler and sets app config.
  use ExUnit.Case, async: false

  require Logger

  alias ExAthena.Web.CrashLog
  alias Mix.Tasks.Athena.Chat

  @model "gemini-flash-lite-latest"
  @typed "chat-text-ZEBRA-4711"
  @reply ~s({"candidates":[{"content":{"role":"model","parts":[{"text":"REPLY-WORDS-9981"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":3,"candidatesTokenCount":5,"totalTokenCount":8}})

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    bypass = Bypass.open()
    saved_bodies = Application.fetch_env(:ex_athena, :log_bodies)
    saved_level = Logger.level()
    Logger.configure(level: :debug)

    on_exit(fn ->
      ExAthena.LogFile.detach()
      CrashLog.uninstall()
      Logger.configure(level: saved_level)

      case saved_bodies do
        {:ok, value} -> Application.put_env(:ex_athena, :log_bodies, value)
        :error -> Application.delete_env(:ex_athena, :log_bodies)
      end
    end)

    Application.delete_env(:ex_athena, :log_bodies)
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    Bypass.stub(bypass, "POST", "/v1beta/models/#{@model}:generateContent", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, @reply)
    end)

    %{bypass: bypass, path: Path.join(dir, "chat.log")}
  end

  defp send_message(bypass) do
    ExAthena.query(@typed,
      provider: :gemini,
      model: @model,
      api_key: "test-key-368",
      base_url: "http://localhost:#{bypass.port}/v1beta"
    )
  end

  defp read_log(path) do
    Logger.flush()
    ExAthena.LogFile.detach()
    File.read!(path)
  end

  test "the --log file shows a request went out but not the typed text or the reply",
       %{bypass: bypass, path: path} do
    Chat.start_log([log: true], path)
    assert {:ok, _} = send_message(bypass)

    log = read_log(path)
    assert log =~ "←done"
    refute log =~ @typed
    refute log =~ "REPLY-WORDS"
  end

  defmodule Holder do
    use GenServer
    def init(state), do: {:ok, state}
    def handle_cast(:crash, _state), do: raise("boom")
  end

  test "a crash report in the --log file names neither the chat text nor the state",
       %{path: path} do
    Chat.start_log([log: true], path)
    Process.flag(:trap_exit, true)
    {:ok, pid} = GenServer.start_link(Holder, %{messages: [@typed]})
    GenServer.cast(pid, :crash)
    assert_receive {:EXIT, ^pid, _}, 2_000

    log = read_log(path)
    assert log =~ "RuntimeError"
    refute log =~ @typed
  end

  test "without --log nothing changes: the setting stays and bodies are still logged", %{
    bypass: bypass,
    path: path
  } do
    Chat.start_log([], path)
    refute File.exists?(path)
    assert :error = Application.fetch_env(:ex_athena, :log_bodies)

    # Control: the same call logs the text when bodies are on, so the test above
    # would see it if the task did not turn it off.
    ExAthena.LogFile.attach!(path)
    assert {:ok, _} = send_message(bypass)
    assert read_log(path) =~ @typed
  end
end
