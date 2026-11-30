defmodule ExAthena.Terminal.ServerTest do
  @moduledoc """
  One GenServer per terminal: owns an interactive shell via erlexec, streams
  output (as themed HTML) to its owner, runs commands, interrupts (SIGINT),
  and dies with its owner. Real shell — async assertions wait on output.
  """
  use ExUnit.Case, async: false

  alias ExAthena.Terminal.Server

  setup do
    dir = Path.join(System.tmp_dir!(), "term_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  # A clean, fast, deterministic shell for tests (the default sources the
  # dev's real interactive rc, which is slow/variable in CI).
  @clean_shell [~c"/bin/bash", ~c"--norc", ~c"--noprofile", ~c"-i"]

  defp start(dir) do
    id = "t-#{System.unique_integer([:positive])}"
    {:ok, pid} = Server.start_link(id: id, owner: self(), cwd: dir, shell_cmd: @clean_shell)
    {id, pid}
  end

  test "streams command output to the owner as {:term_output, id, html}", %{dir: dir} do
    {id, _pid} = start(dir)

    Server.input(id, "echo hello-from-shell\n")

    assert collect_until(id, "hello-from-shell", "")
  end

  # xterm.js has no local echo — a character only appears because the pty
  # echoed it back. erlexec creates the pty with echo DISABLED unless
  # `pty_echo` is passed ("Allow the pty to run in echo mode, disabled by
  # default"), so everything the user typed was invisible: the shell ran the
  # command and printed its output, but the command line itself never
  # appeared.
  test "echoes typed input back so the user can see what they type", %{dir: dir} do
    {id, _pid} = start(dir)

    # Deliberately no newline: nothing is executed, so anything that comes
    # back is the echo of the keystrokes themselves.
    Server.input(id, "echo not-executed-yet")

    assert collect_until(id, "echo not-executed-yet", "")
  end

  test "runs in the given cwd", %{dir: dir} do
    {id, _pid} = start(dir)

    Server.input(id, "pwd\n")

    # macOS /tmp is a symlink to /private/tmp — match the leaf.
    assert collect_until(id, Path.basename(dir), "")
  end

  test "interrupt sends SIGINT to a running command", %{dir: dir} do
    {id, _pid} = start(dir)

    # Long sleep, then interrupt it — the shell should regain its prompt
    # and accept a follow-up command quickly.
    Server.input(id, "sleep 30\n")
    Process.sleep(300)
    Server.interrupt(id)
    Process.sleep(200)
    Server.input(id, "echo after-interrupt\n")

    assert collect_until(id, "after-interrupt", "")
  end

  describe "sanitize_replay/1 (strips device-query requests)" do
    test "removes DSR / DA / DECRQM / OSC-color queries, keeps real content + SGR" do
      input =
        "before \e[6n\e[5n mid \e[c\e[>c\e[?2026$p \e]11;?\a \e]10;?\e\\ " <>
          "\e[1;32mgreen\e[0m after"

      out = Server.sanitize_replay(input)

      # Query requests gone.
      refute out =~ "\e[6n"
      refute out =~ "\e[5n"
      refute out =~ "\e[c"
      refute out =~ "\e[>c"
      refute out =~ "$p"
      refute out =~ "\e]11;?"
      refute out =~ "\e]10;?"

      # Real text + SGR styling preserved.
      assert out =~ "before"
      assert out =~ "mid"
      assert out =~ "after"
      assert out =~ "\e[1;32mgreen\e[0m"
    end

    test "leaves query-free output untouched" do
      plain = "\e[34mDownloads\e[0m  README.md\r\n$ "
      assert Server.sanitize_replay(plain) == plain
    end
  end

  test "the server dies when its owner dies (shared-fate cleanup)", %{dir: dir} do
    id = "t-#{System.unique_integer([:positive])}"

    owner =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    {:ok, pid} = Server.start_link(id: id, owner: owner, cwd: dir, shell_cmd: @clean_shell)
    ref = Process.monitor(pid)

    send(owner, :stop)

    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
  end

  # A restarted terminal had no owner, stopped at once and restarted again,
  # until the terminal supervisor gave up and took every open terminal with it.
  test "a supervised terminal stays down once its owner leaves", %{dir: dir} do
    supervisor = Process.whereis(ExAthena.Terminal.Supervisor)
    id = "t-#{System.unique_integer([:positive])}"
    owner = spawn(fn -> receive do: (:stop -> :ok) end)
    before = DynamicSupervisor.count_children(supervisor).active

    {:ok, pid} = Server.start_for(id: id, owner: owner, cwd: dir, shell_cmd: @clean_shell)
    ref = Process.monitor(pid)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000

    # The supervisor handles the exit before this request. It drops a
    # temporary child there, and starts a permanent one again.
    _ = :sys.get_state(supervisor)
    assert DynamicSupervisor.count_children(supervisor).active == before
    assert Process.whereis(ExAthena.Terminal.Supervisor) == supervisor
  end

  # Drain term_output until `needle` appears (or timeout). Assertions must
  # accumulate rather than read one chunk: with the pty echoing, a command's
  # first chunk is usually the keystrokes, and its result arrives in a later
  # one — `pwd` returns "pwd" before it returns the directory.
  defp collect_until(_id, needle, acc) when is_binary(acc) do
    if acc =~ needle do
      true
    else
      receive do
        {:term_output, _id, html} ->
          collect_until(nil, needle, acc <> IO.iodata_to_binary(html))
      after
        5_000 -> false
      end
    end
  end
end
