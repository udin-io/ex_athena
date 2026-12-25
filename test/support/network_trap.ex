defmodule ExAthena.Test.NetworkTrap do
  @moduledoc """
  Sends every HTTP request this VM makes to one local stand-in, whatever host
  the request names, and records the host.

  ExAthena sends through two Finch pools: req_llm's and Req's own. `install/1`
  replaces both with pools whose proxy is a Bypass server, so a request for
  `localhost:11434` and one for a cloud host both arrive here and nowhere else.
  Req opens another pool for a request with its own `connect_options`, so the
  trap drops that option and the request takes the replaced pool.
  An `https` request arrives as a `CONNECT`, which carries no prompt.

  req_llm's own fallback address for the `openai` tag is set to
  `http://cloud.test`, so a call that leaves the address out shows up as a
  request for that host.

  Every `*_API_KEY` variable is removed for the length of the test. Use it only
  from an `async: false` module.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 2]

  @cloud_host "cloud.test"

  @type reply ::
          {:text, String.t()} | {:tool, String.t(), map()} | {:json, map()} | {:status, integer()}

  def cloud_host, do: @cloud_host

  @doc "Install the trap. `reply` gets the path and the decoded body of each request."
  @spec install((String.t(), map() -> reply())) :: :ok
  def install(reply) do
    clear_api_keys()
    bypass = Bypass.open()
    test_pid = self()

    Bypass.stub(bypass, :any, :any, fn conn -> answer(conn, test_pid, reply) end)

    for name <- [ReqLLM.Finch, Req.Finch], do: proxy_pool(name, bypass.port)

    defaults = Application.get_env(:req, :default_options, [])
    put_env(:req, :default_options, Keyword.put(defaults, :adapter, __MODULE__))
    put_env(:req_llm, :openai, base_url: "http://#{@cloud_host}/v1")
  end

  @doc "The Req adapter while the trap is on."
  def run(request),
    do: request |> Req.Request.delete_option(:connect_options) |> Req.Finch.run()

  @doc "The `authorization` headers `host` received since the last call."
  def keys_sent_to(host) do
    receive do
      {:trapped_key, ^host, key} -> [key | keys_sent_to(host)]
    after
      0 -> []
    end
  end

  @doc "Every `{host, port, path}` requested since the last call, oldest first."
  def requests do
    receive do
      {:trapped, request} -> [request | requests()]
    after
      0 -> []
    end
  end

  @doc "Set an application variable and put the old value back after the test."
  def put_env(app, key, value) do
    saved = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case saved do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  defp clear_api_keys do
    saved = Enum.filter(System.get_env(), fn {name, _} -> String.ends_with?(name, "_API_KEY") end)
    for {name, _} <- saved, do: System.delete_env(name)
    on_exit(fn -> System.put_env(saved) end)
  end

  defp proxy_pool(name, port) do
    # Finch gives the pool's own name to its registry; this is the whole tree.
    pid = Process.whereis(Module.concat(name, "Supervisor"))
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    [supervisor | _] = Keyword.fetch!(dictionary, :"$ancestors")

    {id, _, _, _} =
      supervisor |> Supervisor.which_children() |> Enum.find(&(elem(&1, 1) == pid))

    :ok = Supervisor.terminate_child(supervisor, id)
    # Runs after ExUnit has stopped the replacement, so the name is free again.
    on_exit(fn -> {:ok, _} = Supervisor.restart_child(supervisor, id) end)

    start_supervised!(
      {Finch,
       name: name,
       pools: %{
         default: [protocols: [:http1], conn_opts: [proxy: {:http, "127.0.0.1", port, []}]]
       }},
      id: {__MODULE__, name}
    )
  end

  defp answer(conn, test_pid, reply) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    send(test_pid, {:trapped, {conn.host, conn.port, conn.request_path}})

    for key <- Plug.Conn.get_req_header(conn, "authorization"),
        do: send(test_pid, {:trapped_key, conn.host, key})

    body = if raw == "", do: %{}, else: Jason.decode!(raw)

    case reply.(conn.request_path, body) do
      {:status, status} -> Plug.Conn.resp(conn, status, "")
      {:json, map} -> json(conn, map)
      message -> if body["stream"], do: sse(conn, message), else: json(conn, completion(message))
    end
  end

  defp json(conn, map) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(200, Jason.encode!(map))
  end

  defp completion(message) do
    {fields, finish} = message_fields(message)

    %{
      "id" => "c1",
      "object" => "chat.completion",
      "model" => "m",
      "choices" => [
        %{
          "index" => 0,
          "message" => Map.put(fields, "role", "assistant"),
          "finish_reason" => finish
        }
      ],
      "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
    }
  end

  defp sse(conn, message) do
    {fields, finish} = message_fields(message)

    choices = [
      %{"index" => 0, "delta" => Map.put(fields, "role", "assistant"), "finish_reason" => nil},
      %{"index" => 0, "delta" => %{}, "finish_reason" => finish}
    ]

    events =
      for choice <- choices do
        chunk = %{
          "id" => "c1",
          "object" => "chat.completion.chunk",
          "model" => "m",
          "choices" => [choice]
        }

        "data: #{Jason.encode!(chunk)}\n\n"
      end

    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream")
    |> Plug.Conn.resp(200, Enum.join(events) <> "data: [DONE]\n\n")
  end

  defp message_fields({:text, text}), do: {%{"content" => text}, "stop"}

  defp message_fields({:tool, name, arguments}) do
    call = %{
      "index" => 0,
      "id" => "call_1",
      "type" => "function",
      "function" => %{"name" => name, "arguments" => Jason.encode!(arguments)}
    }

    {%{"content" => nil, "tool_calls" => [call]}, "tool_calls"}
  end
end
