defmodule ExAthena.Loop.SubAgentSpendTest do
  @moduledoc """
  `:max_budget_usd` and `:max_input_tokens` limit a run together with its
  sub-agents, and the `Result` shows what they all spent (issue 385).
  """
  use ExUnit.Case, async: true

  @moduletag :sensitive
  @moduletag :capture_log
  @moduletag :tmp_dir

  alias ExAthena.{Loop, Response, Result}
  alias ExAthena.Loop.Inference
  alias ExAthena.Messages.ToolCall
  alias ExAthena.Providers.Mock
  alias ExAthena.Tools.{Bash, Finish, Glob, ReadSummary, SpawnAgent, TodoWrite, WebFetch, Write}

  # A provider named as a module, so tools that make their own model call reach
  # it too. The main run calls the tool its prompt names, then stops; any other
  # call is a tool's own, and costs 0.25.
  defmodule PricedProvider do
    @moduledoc false
    @behaviour ExAthena.Provider

    @impl true
    def capabilities, do: Mock.capabilities()

    @impl true
    def query(%{system_prompt: "MAIN" <> _} = request, _opts) do
      if Enum.any?(request.messages, &(&1.role == :tool)) do
        {:ok, %Response{text: "done", finish_reason: :stop, usage: %{total_cost: 0.1}}}
      else
        [name, json] =
          request.messages |> List.last() |> Map.fetch!(:content) |> String.split(" ", parts: 2)

        call = %ToolCall{id: "t1", name: name, arguments: Jason.decode!(json)}

        {:ok,
         %Response{
           text: "",
           tool_calls: [call],
           finish_reason: :tool_calls,
           usage: %{total_cost: 0.1}
         }}
      end
    end

    def query(_request, _opts) do
      {:ok, %Response{text: "a summary", finish_reason: :stop, usage: %{total_cost: 0.25}}}
    end
  end

  # A mode of a host's own, which calls the provider without `Loop.Inference`.
  defmodule DirectMode do
    @moduledoc false
    @behaviour ExAthena.Loop.Mode

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def iterate(state) do
      budget = ExAthena.Budget.add(state.budget, %{input_tokens: 5}, 0.3)
      messages = state.messages ++ [ExAthena.Messages.assistant("done")]
      {:halt, %{state | budget: budget, messages: messages}}
    end
  end

  # A step that pays for a call and then drops the state that holds its cost, as
  # a compaction with an empty summary does.
  defmodule ForgetfulMode do
    @moduledoc false
    @behaviour ExAthena.Loop.Mode

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def iterate(state) do
      request = %{state.request_template | messages: state.messages}

      {:ok, _response, _paid_state} =
        Inference.call(state, request, purpose: :turn, starvation: :tolerate)

      {:halt, %{state | messages: state.messages ++ [ExAthena.Messages.assistant("done")]}}
    end
  end

  # Runs two sub-agents at the same time, as a host's own tool can.
  defmodule SpawnTwo do
    @moduledoc false
    @behaviour ExAthena.Tool

    @impl true
    def name, do: "spawn_two"
    @impl true
    def description, do: "two sub-agents side by side"
    @impl true
    def schema, do: %{type: "object", properties: %{}}

    @impl true
    def execute(_args, ctx) do
      1..2
      |> Enum.map(fn _ ->
        Task.async(fn -> SpawnAgent.execute(%{"prompt" => "CHILD"}, ctx) end)
      end)
      |> Task.await_many(30_000)

      {:ok, "both ended"}
    end
  end

  defp usage(nil, tokens), do: %{input_tokens: tokens, output_tokens: 1, total_tokens: tokens + 1}
  defp usage(cost, tokens), do: Map.put(usage(nil, tokens), :total_cost, cost)

  defp say(cost, tokens \\ 10) do
    %Response{text: "done", finish_reason: :stop, provider: :mock, usage: usage(cost, tokens)}
  end

  defp call(name, args, cost, tokens \\ 10) do
    id = "c#{System.unique_integer([:positive])}"

    %Response{
      text: "",
      tool_calls: [%ToolCall{id: id, name: name, arguments: args}],
      finish_reason: :tool_calls,
      provider: :mock,
      usage: usage(cost, tokens)
    }
  end

  # New arguments each time, so the run never looks stuck.
  defp keep_working(cost, tokens \\ 10),
    do: call("glob", %{"pattern" => "#{System.unique_integer([:positive])}*"}, cost, tokens)

  # `agents` maps the word an agent's prompt starts with to what it answers;
  # the function gets how many tool results the agent has seen. `:other`
  # answers a call with any other prompt. Each call is reported to the test.
  defp run(dir, agents, opts \\ []) do
    test = self()

    responder = fn request ->
      prompt = Enum.find(request.messages, &(&1.role == :user)).content
      name = prompt |> String.split(~r/\W/, parts: 2) |> hd()
      send(test, {:model_call, name, request})
      answer = Map.get(agents, name) || Map.fetch!(agents, :other)
      answer.(Enum.count(request.messages, &(&1.role == :tool)))
    end

    {spawn_opts, opts} = Keyword.pop(opts, :spawn_opts, [])
    mock = [provider: :mock, mock: [responder: responder], memory: false]

    {:ok, %Result{} = result} =
      Loop.run(
        "PARENT",
        [
          tools: [Bash, Finish, Glob, SpawnAgent, SpawnTwo, TodoWrite, Write],
          cwd: dir,
          assigns: %{spawn_agent_opts: spawn_opts ++ mock}
        ] ++ opts ++ mock
      )

    result
  end

  defp calls(name, count \\ 0) do
    receive do
      {:model_call, ^name, _request} -> calls(name, count + 1)
    after
      0 -> count
    end
  end

  test "a run stops once it and its sub-agent together reach the cost limit", %{tmp_dir: dir} do
    result =
      run(
        dir,
        %{
          "PARENT" => fn _ -> call("spawn_agent", %{"prompt" => "CHILD"}, 0.4) end,
          "CHILD" => fn _ -> say(0.9) end
        },
        max_budget_usd: 1.0
      )

    assert result.finish_reason == :error_max_budget_usd
    assert_in_delta result.cost_usd, 1.3, 1.0e-9
    assert calls("PARENT") == 1
  end

  test "a sub-agent of a sub-agent is counted once", %{tmp_dir: dir} do
    result =
      run(dir, %{
        "PARENT" => fn
          0 -> call("spawn_agent", %{"prompt" => "CHILD"}, 0.1)
          _ -> say(0.1)
        end,
        "CHILD" => fn
          0 -> call("spawn_agent", %{"prompt" => "GRANDCHILD"}, 0.02)
          _ -> say(0.02)
        end,
        "GRANDCHILD" => fn _ -> put_in(say(0.003).usage[:reasoning_tokens], 1) end
      })

    assert result.finish_reason == :stop
    assert_in_delta result.cost_usd, 0.243, 1.0e-9

    assert result.usage ==
             %{input_tokens: 50, output_tokens: 5, total_tokens: 55, reasoning_tokens: 1}
  end

  for {how, second_call, spawn_opts} <- [
        {"is stopped on its time limit", quote(do: Process.sleep(:infinity)),
         [timeout_ms: 1_000]},
        {"crashes", quote(do: exit(:boom)), []}
      ] do
    test "a sub-agent that #{how} is counted", %{tmp_dir: dir} do
      result =
        run(
          dir,
          %{
            "PARENT" => fn
              0 -> call("spawn_agent", %{"prompt" => "CHILD"}, 0.1)
              _ -> say(0.1)
            end,
            "CHILD" => fn
              0 -> keep_working(0.5)
              _ -> unquote(second_call)
            end
          },
          spawn_opts: unquote(spawn_opts)
        )

      assert calls("CHILD") == 2
      assert_in_delta result.cost_usd, 0.7, 1.0e-9
    end
  end

  test "a sub-agent spends no more than its parent has left, whatever it asks for",
       %{tmp_dir: dir} do
    result =
      run(
        dir,
        %{
          "PARENT" => fn _ ->
            call("spawn_agent", %{"prompt" => "CHILD", "max_budget_usd" => 50}, 0.4)
          end,
          "CHILD" => fn _ -> keep_working(0.25) end
        },
        max_budget_usd: 1.0,
        spawn_opts: [max_budget_usd: 50.0]
      )

    # 0.40 + 3 x 0.25: the third call passes the limit, and there is no fourth.
    assert calls("CHILD") == 3
    assert result.finish_reason == :error_max_budget_usd
    assert_in_delta result.cost_usd, 1.15, 1.0e-9
  end

  test "sub-agents side by side share what is left", %{tmp_dir: dir} do
    result =
      run(
        dir,
        %{
          "PARENT" => fn _ -> call("spawn_two", %{}, 0.2) end,
          "CHILD" => fn _ -> keep_working(0.1) end
        },
        max_budget_usd: 1.0
      )

    # Each could spend the whole 0.80 alone. Together they pass the limit by no
    # more than one call that was already going.
    assert result.finish_reason == :error_max_budget_usd
    assert result.cost_usd >= 1.0 - 1.0e-9
    assert result.cost_usd <= 1.1 + 1.0e-9
  end

  test "a sub-agent without a known price adds its tokens and leaves the cost as it was",
       %{tmp_dir: dir} do
    agents = fn parent_cost ->
      %{
        "PARENT" => fn
          0 -> call("spawn_agent", %{"prompt" => "CHILD"}, parent_cost)
          _ -> say(parent_cost)
        end,
        "CHILD" => fn _ -> say(nil) end
      }
    end

    assert %{cost_usd: nil, usage: %{input_tokens: 30}} = run(dir, agents.(nil))
    assert_in_delta run(dir, agents.(0.1)).cost_usd, 0.2, 1.0e-9
  end

  test "input tokens of a sub-agent count against the run's token limit", %{tmp_dir: dir} do
    result =
      run(
        dir,
        %{
          "PARENT" => fn _ -> call("spawn_agent", %{"prompt" => "CHILD"}, nil, 400) end,
          "CHILD" => fn _ -> keep_working(nil, 250) end
        },
        max_input_tokens: 1_000
      )

    assert result.finish_reason == :error_max_input_tokens
    assert result.usage.input_tokens == 1_150
    assert calls("CHILD") == 3
    assert calls("PARENT") == 1
  end

  test "a run is told to wrap up when its sub-agent has used most of its tokens",
       %{tmp_dir: dir} do
    run(
      dir,
      %{
        "PARENT" => fn
          0 -> call("spawn_agent", %{"prompt" => "CHILD"}, nil, 100)
          _ -> say(nil, 100)
        end,
        "CHILD" => fn _ -> say(nil, 700) end
      },
      max_input_tokens: 1_000
    )

    assert_received {:model_call, "PARENT", first}
    assert_received {:model_call, "PARENT", second}
    refute inspect(first.messages, limit: :infinity) =~ "near the end of your budget"
    assert inspect(second.messages, limit: :infinity) =~ "near the end of your budget"
  end

  test "a sub-agent whose mode calls the provider itself is counted", %{tmp_dir: dir} do
    result =
      run(
        dir,
        %{
          "PARENT" => fn
            0 -> call("spawn_agent", %{"prompt" => "CHILD"}, 0.1)
            _ -> say(0.1)
          end
        },
        spawn_opts: [mode: DirectMode]
      )

    assert_in_delta result.cost_usd, 0.5, 1.0e-9
  end

  test "a call whose answer the run threw away is counted", %{tmp_dir: dir} do
    result = run(dir, %{"PARENT" => fn _ -> say(0.7) end}, mode: ForgetfulMode)
    assert_in_delta result.cost_usd, 0.7, 1.0e-9
  end

  test "a run that finishes in the turn its sub-agent reached the limit stays finished",
       %{tmp_dir: dir} do
    todo = %{"content" => "check it", "status" => "pending", "activeForm" => "checking"}

    # An unchecked file and an open step each ask for one more turn, unless
    # the run has none left.
    calls = [
      {"write", %{"path" => "a.ex", "content" => "defmodule A do\nend\n"}},
      {"spawn_agent", %{"prompt" => "CHILD"}},
      {"finish", %{"deliverable" => "all done"}}
    ]

    turn = %{
      call("write", %{}, 0.3)
      | tool_calls:
          for({name, args} <- calls, do: %ToolCall{id: name, name: name, arguments: args})
    }

    result =
      run(
        dir,
        %{
          "PARENT" => fn
            0 -> call("todo_write", %{"todos" => [todo]}, 0.1)
            _ -> turn
          end,
          "CHILD" => fn _ -> say(0.9) end
        },
        max_budget_usd: 1.0,
        phase: :accept_edits
      )

    assert File.exists?(Path.join(dir, "a.ex"))
    assert result.finish_reason == :submitted
    assert result.deliverable == "all done"
    assert_in_delta result.cost_usd, 1.3, 1.0e-9
  end

  test "the report written about a sub-agent is counted", %{tmp_dir: dir} do
    result =
      run(
        dir,
        %{
          "PARENT" => fn
            0 -> call("spawn_agent", %{"prompt" => "CHILD"}, 0.1)
            _ -> say(0.1)
          end,
          "CHILD" => fn _ -> say(0.1) end,
          :other => fn _ -> say(0.05) end
        },
        spawn_opts: [summarise_reports: true]
      )

    assert_in_delta result.cost_usd, 0.35, 1.0e-9
  end

  describe "a tool that asks a model" do
    defp run_tool(dir, tool, args, opts \\ []) do
      {:ok, result} =
        Loop.run("#{tool.name()} #{Jason.encode!(args)}",
          provider: PricedProvider,
          system_prompt: "MAIN",
          tools: [tool],
          cwd: dir,
          memory: false,
          allow_local_hosts: true,
          max_budget_usd: opts[:max_budget_usd]
        )

      result
    end

    test "to summarise a file is counted", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "a.ex"), "defmodule A do\nend\n")
      result = run_tool(dir, ReadSummary, %{path: "a.ex"})
      assert_in_delta result.cost_usd, 0.45, 1.0e-9
    end

    test "is refused in a turn that reached the limit", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "a.ex"), "defmodule A do\nend\n")
      result = run_tool(dir, ReadSummary, %{path: "a.ex"}, max_budget_usd: 0.1)
      assert result.finish_reason == :error_max_budget_usd
      assert_in_delta result.cost_usd, 0.1, 1.0e-9
    end

    test "to summarise a web page is counted", %{tmp_dir: dir} do
      bypass = Bypass.open()
      page = String.duplicate("word ", 20_000)
      Bypass.expect_once(bypass, "GET", "/", &Plug.Conn.resp(&1, 200, page))

      result = run_tool(dir, WebFetch, %{url: "http://localhost:#{bypass.port}/", query: "words"})
      assert_in_delta result.cost_usd, 0.45, 1.0e-9
    end
  end
end
