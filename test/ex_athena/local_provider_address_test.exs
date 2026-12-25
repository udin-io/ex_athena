defmodule ExAthena.LocalProviderAddressTest do
  @moduledoc """
  A local provider never sends a prompt to a cloud address (issue #379).

  Every request goes to `ExAthena.Test.NetworkTrap`, so no test here reaches a
  real server, and each asserts which host the request named.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias ExAthena.Agents.{Definition, Summariser, Transcript}
  alias ExAthena.Compactors.Summary
  alias ExAthena.{Error, Messages, Request}
  alias ExAthena.Providers.ReqLLM, as: Adapter
  alias ExAthena.Test.NetworkTrap

  @endpoint ExAthena.Web.Endpoint
  @model "local-model"
  @cloud NetworkTrap.cloud_host()
  @chat "/v1/chat/completions"

  @local [{:ollama, 11_434}, {:llamacpp, 8080}, {:exo, 52_415}]

  setup do
    for provider <- [:ollama, :llamacpp, :exo, :openai, :openai_compatible],
        do: NetworkTrap.put_env(:ex_athena, provider, [])

    # Only the test that asks for it adds a summary call to a helper's run.
    NetworkTrap.put_env(:ex_athena, :agents, summarise_reports: 0)

    NetworkTrap.install(&reply/2)

    # The exo adapter remembers for 30 s that a model runs, by address.
    on_exit(fn ->
      for {{:exo_instance_ok, _, _} = key, _} <- :persistent_term.get(),
          do: :persistent_term.erase(key)
    end)
  end

  defp reply("/state/instances", _body),
    do: {:json, %{"i" => %{"Ring" => %{"shardAssignments" => %{"modelId" => @model}}}}}

  defp reply("/v1/embeddings", _body) do
    {:json,
     %{
       "object" => "list",
       "model" => @model,
       "data" => [%{"object" => "embedding", "index" => 0, "embedding" => [0.1, 0.2]}],
       "usage" => %{"prompt_tokens" => 1, "total_tokens" => 1}
     }}
  end

  defp reply(@chat, body) do
    text = inspect(body["messages"], limit: :infinity, printable_limit: :infinity)

    cond do
      text =~ "answer in JSON" ->
        {:text, ~s({"answer": "yes"})}

      text =~ "look around" or text =~ "call_1" ->
        {:text, "local answer"}

      text =~ "READ IT" ->
        {:tool, "read_summary", %{"path" => "notes.txt"}}

      text =~ "DELEGATE IT" ->
        {:tool, "spawn_agent", %{"prompt" => "look around"}}

      text =~ "use a helper" or text =~ "use the scout" ->
        {:tool, "spawn_agent", spawn_args(text)}

      true ->
        {:text, "local answer"}
    end
  end

  defp reply(_path, _body), do: {:status, 404}

  defp spawn_args(text) do
    cond do
      text =~ "use the scout to read" -> %{"agent" => "scout", "prompt" => "READ IT"}
      text =~ "use the scout to delegate" -> %{"agent" => "scout", "prompt" => "DELEGATE IT"}
      text =~ "use the scout" -> %{"agent" => "scout", "prompt" => "look around"}
      true -> %{"prompt" => "look around"}
    end
  end

  # A chat on a cloud provider hands `task` to a helper on `provider`. Returns
  # where each model call went, in order.
  defp cloud_chat_with_local_scout(task, provider) do
    scout = %Definition{
      name: "scout",
      description: "looks around",
      provider: provider,
      model: @model
    }

    opts =
      run_opts(:openai,
        base_url: "http://#{@cloud}/v1",
        api_key: "cloud-key",
        tools: ["spawn_agent"],
        assigns: %{agents: %{"scout" => scout}}
      )

    File.write!(Path.join(opts[:cwd], "notes.txt"), "a private note")
    assert {:ok, _} = ExAthena.run(task, opts)

    for {host, port, @chat} <- NetworkTrap.requests(), do: {host, port}
  end

  # Every request went to this provider's own machine, and at least `at_least`
  # of them carried a prompt.
  defp assert_only_local(port, at_least, path \\ @chat) do
    requests = NetworkTrap.requests()

    assert Enum.uniq(for {host, port, _} <- requests, do: {host, port}) == [{"localhost", port}],
           "requests: #{inspect(requests)}"

    assert Enum.count(requests, &(elem(&1, 2) == path)) >= at_least,
           "requests: #{inspect(requests)}"
  end

  defp run_over?(view) do
    render(view) =~ "local answer" and not :sys.get_state(view.pid).socket.assigns.streaming
  end

  defp eventually(check, tries \\ 250) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  defp tmp_cwd do
    dir = Path.join(System.tmp_dir!(), "ex_athena_379_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp run_opts(provider, extra \\ []) do
    Keyword.merge(
      [provider: provider, model: @model, tools: [], memory: false, skills: %{}, cwd: tmp_cwd()],
      extra
    )
  end

  test "the trap records a call with no address as the cloud host" do
    ExAthena.query("hi", provider: :openai, model: "gpt-4o-mini", api_key: "not-a-key")
    assert [{@cloud, 80, _} | _] = NetworkTrap.requests()
  end

  for {provider, port} <- @local do
    describe "#{provider} with no address" do
      @describetag provider: provider, port: port

      test "query", %{provider: provider, port: port} do
        assert {:ok, %{text: "local answer"}} =
                 ExAthena.query("hi", provider: provider, model: @model)

        assert_only_local(port, 1)
      end

      test "stream", %{provider: provider, port: port} do
        assert {:ok, %{text: "local answer"}} =
                 ExAthena.stream("hi", fn _ -> :ok end, provider: provider, model: @model)

        assert_only_local(port, 1)
      end

      test "embed", %{provider: provider, port: port} do
        assert {:ok, %{embeddings: [[0.1, 0.2]]}} =
                 ExAthena.embed("hi", provider: provider, model: @model)

        assert_only_local(port, 1, "/v1/embeddings")
      end

      test "extract_structured", %{provider: provider, port: port} do
        assert {:ok, %{"answer" => "yes"}} =
                 ExAthena.extract_structured("answer in JSON",
                   provider: provider,
                   model: @model,
                   schema: %{"type" => "object"},
                   # req_llm refuses the `:json` this call asks for.
                   provider_opts: [response_format: %{type: "json_object"}]
                 )

        assert_only_local(port, 1)
      end

      test "StructuredOutput.request", %{provider: provider, port: port} do
        assert {:ok, %{"answer" => "yes"}} =
                 ExAthena.StructuredOutput.request("answer in JSON", %{"type" => "object"},
                   provider: provider,
                   model: @model,
                   capabilities: %{structured_output: true}
                 )

        assert_only_local(port, 1)
      end

      test "run, plain and streamed", %{provider: provider, port: port} do
        assert {:ok, %{text: "local answer"}} = ExAthena.run("hi", run_opts(provider))

        assert {:ok, %{text: "local answer"}} =
                 ExAthena.run("hi", run_opts(provider, on_event: fn _ -> :ok end))

        assert_only_local(port, 2)
      end

      test "run with the provider taken from config", %{provider: provider, port: port} do
        NetworkTrap.put_env(:ex_athena, :default_provider, provider)

        assert {:ok, %{text: "local answer"}} =
                 ExAthena.run("hi", provider |> run_opts() |> Keyword.delete(:provider))

        assert_only_local(port, 1)
      end

      test "a helper and the summary of its work", %{provider: provider, port: port} do
        NetworkTrap.put_env(:ex_athena, :agents, summarise_reports: 1)

        assert {:ok, %{text: "local answer"}} =
                 ExAthena.run("use a helper", run_opts(provider, tools: ["spawn_agent"]))

        # The parent twice, the helper, the summary of the helper's transcript.
        assert_only_local(port, 4)
      end

      test "the summariser on its own", %{provider: provider, port: port} do
        path = Path.join(tmp_cwd(), "worker.ndjson")
        Transcript.write(path, {:assistant_turn, %{text: "I found it."}})

        assert {:ok, "local answer"} =
                 Summariser.summarise(path, provider: provider, model: @model)

        assert_only_local(port, 1)
      end

      test "compaction", %{provider: provider, port: port} do
        test_pid = self()
        # The loop asks an unloaded compactor nothing.
        Code.ensure_loaded!(Summary)

        history =
          for n <- 1..12, do: Messages.user("turn #{n} " <> String.duplicate("word ", 200))

        ExAthena.run(
          "hi",
          run_opts(provider,
            messages: history,
            compactor: Summary,
            capabilities: %{max_tokens: 2_000, max_tokens_guess: false},
            on_event: &send(test_pid, {:event, &1})
          )
        )

        assert_received {:event, {:model_call, %{purpose: :compaction_summary, ok?: true}}}
        assert_only_local(port, 1)
      end

      test "the web chat", %{provider: provider, port: port} do
        NetworkTrap.put_env(:ex_athena, :default_provider, provider)
        NetworkTrap.put_env(:ex_athena, provider, model: @model)

        start_supervised!(@endpoint)
        start_supervised!({Registry, keys: :unique, name: ExAthena.Web.RunRegistry})

        start_supervised!(
          {DynamicSupervisor, name: ExAthena.Web.RunSupervisor, strategy: :one_for_one}
        )

        {:ok, view, _html} = live(build_conn(), "/")
        render_hook(view, "open_recent", %{"cwd" => tmp_cwd()})
        render_submit(view, "send", %{"text" => "hello"})

        assert_receive {:trapped, {host, seen_port, @chat}}, 5_000
        assert {host, seen_port} == {"localhost", port}
        assert eventually(fn -> run_over?(view) end)
        assert_only_local(port, 0)
      end

      test "a blank or nil address counts as none", %{provider: provider, port: port} do
        for blank <- [nil, "", "  "] do
          assert {:ok, _} =
                   ExAthena.query("hi", provider: provider, model: @model, base_url: blank)

          NetworkTrap.put_env(:ex_athena, provider, base_url: blank)
          assert {:ok, _} = ExAthena.query("hi", provider: provider, model: @model)
          assert {:ok, %{text: "local answer"}} = ExAthena.run("hi", run_opts(provider))
        end

        assert_only_local(port, 9)
      end

      test "a cloud provider's settings do not lend it their address",
           %{provider: provider, port: port} do
        for cloud <- [:openai, :openai_compatible] do
          NetworkTrap.put_env(:ex_athena, cloud,
            base_url: "http://#{@cloud}/v1",
            provider_opts: [base_url: "http://#{@cloud}/v1"]
          )
        end

        opts = [provider: provider, model: @model]
        assert {:ok, _} = ExAthena.query("hi", opts)
        assert {:ok, _} = ExAthena.stream("hi", fn _ -> :ok end, opts)
        assert {:ok, %{text: "local answer"}} = ExAthena.run("hi", run_opts(provider))
        assert_only_local(port, 3)
      end

      test "its configured address is used when the call names none", %{provider: provider} do
        NetworkTrap.put_env(:ex_athena, provider, base_url: "http://gpu.test:9000")

        for cloud <- [:openai, :openai_compatible],
            do: NetworkTrap.put_env(:ex_athena, cloud, base_url: "http://#{@cloud}/v1")

        assert {:ok, _} = ExAthena.query("hi", provider: provider, model: @model, base_url: nil)
        assert {:ok, %{text: "local answer"}} = ExAthena.run("hi", run_opts(provider))

        assert [{"gpu.test", 9000}] ==
                 Enum.uniq(for {host, port, _} <- NetworkTrap.requests(), do: {host, port})
      end

      test "a local helper of a cloud chat does not get the chat's address",
           %{provider: provider, port: port} do
        # The chat asks, its local helper answers, the chat finishes.
        assert cloud_chat_with_local_scout("use the scout", provider) ==
                 [{@cloud, 80}, {"localhost", port}, {@cloud, 80}]

        assert "Bearer cloud-key" in NetworkTrap.keys_sent_to(@cloud)
        refute "Bearer cloud-key" in NetworkTrap.keys_sent_to("localhost")
      end

      test "what a local helper of a cloud chat reads or delegates stays local",
           %{provider: provider, port: port} do
        for task <- ["use the scout to read", "use the scout to delegate"] do
          # The helper asks for a tool, the tool calls a model, the helper ends.
          local = List.duplicate({"localhost", port}, 3)

          assert cloud_chat_with_local_scout(task, provider) ==
                   [{@cloud, 80}] ++ local ++ [{@cloud, 80}]
        end
      end

      test "the adapter stops with an error and sends nothing", %{provider: provider} do
        request = Request.new("hi", model: @model)

        for backend <- [provider, to_string(provider)],
            address <- [[], [base_url: nil], [base_url: " "], [base_url: ~c"http://x"]] do
          opts =
            [openai_compatible_backend: backend, req_llm_provider_tag: "openai", model: @model] ++
              address

          assert {:error, %Error{kind: :bad_request, message: message}} =
                   Adapter.query(request, opts)

          assert message =~ "no address"
          assert {:error, %Error{message: ^message}} = Adapter.stream(request, & &1, opts)
          assert {:error, %Error{message: ^message}} = Adapter.embed("hi", opts)
        end

        assert NetworkTrap.requests() == []
      end

      test "a raw provider option that blanks the address stops the call",
           %{provider: provider} do
        opts = [provider: provider, model: @model, provider_opts: [base_url: nil]]

        assert {:error, %Error{kind: :bad_request}} = ExAthena.query("hi", opts)
        assert {:error, %Error{kind: :bad_request}} = ExAthena.stream("hi", & &1, opts)
        assert {:error, %Error{kind: :bad_request}} = ExAthena.embed("hi", opts)
        assert NetworkTrap.requests() == []
      end
    end
  end
end
