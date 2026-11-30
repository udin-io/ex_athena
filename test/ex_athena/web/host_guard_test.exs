defmodule ExAthena.Web.HostGuardTest do
  @moduledoc """
  Another website, open in the developer's browser, must not reach the web UI
  (issue #302).

  Each test runs the endpoint as `mix athena.web` configures it, on a real
  port, and speaks raw HTTP so it controls every header a browser would send:

    * **DNS rebinding.** A page on `evil.example` whose name points at
      127.0.0.1 sends `Host: evil.example` and an `Origin` that matches it.
      The page, the assets and the websocket refuse it.
    * **Cross-site requests.** A page on another site that calls the UI
      directly sends our Host but its own `Origin` or `Sec-Fetch-Site`. The
      websocket refuses a foreign origin, a `null` one and another local
      port; the pages refuse anything but a plain visit.
    * **CSRF.** The terminal and every other action run as LiveView events on
      the websocket. With a token, a socket that carries the session cookie
      but not the page's CSRF token gets no session, so the mount refuses.
    * **The tokened link.** On a rebound name the host refusal comes before
      the token check, so that page never gets a session.

  Each refusal sits beside a control: the developer's own browser on
  `localhost`, `127.0.0.1` or `[::1]` still loads the page and joins the chat.
  """
  # async: false — the endpoint, its access token and the host policy live in
  # the (global) application env, and the endpoint runs on a real port.
  use ExUnit.Case, async: false

  alias ExAthena.Web.{Auth, Endpoint}
  alias Mix.Tasks.Athena.Web
  alias Phoenix.Socket.Transport

  # The host policy's key, read at run time so this file compiles before it exists.
  @envs [Endpoint, Auth, Module.concat(ExAthena.Web, HostGuard)]

  setup context do
    saved = for key <- @envs, do: {key, Application.fetch_env(:ex_athena, key)}

    # `Web.configure/1` also sets what keeps typed text out of the logs.
    saved_log = [
      {:ex_athena, :log_bodies, Application.fetch_env(:ex_athena, :log_bodies)},
      {:phoenix, :filter_parameters, Application.fetch_env(:phoenix, :filter_parameters)}
    ]

    on_exit(fn ->
      ExAthena.Web.CrashLog.uninstall()

      for {app, key, value} <- saved_log do
        case value do
          {:ok, v} -> Application.put_env(app, key, v)
          :error -> Application.delete_env(app, key)
        end
      end

      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:ex_athena, key, v)
          :error -> Application.delete_env(:ex_athena, key)
        end
      end
    end)

    case start_supervised({Phoenix.PubSub, name: ExAthena.PubSub}) do
      {:ok, _} -> :ok
      {:error, {{:already_started, _}, _}} -> :ok
    end

    port = free_port()
    argv = ["--port", Integer.to_string(port)] ++ Map.get(context, :argv, [])
    settings = Web.settings!(argv, %{})

    if Map.get(context, :serve, true) do
      Web.configure(settings)
      start_supervised!(Endpoint)
    end

    %{port: port, settings: settings}
  end

  describe "the page, on the default local address" do
    test "the developer's browser loads it on localhost, 127.0.0.1 and [::1]", %{port: port} do
      for host <- ["localhost", "127.0.0.1", "[::1]"] do
        assert {200, _headers, body} = get(port, "/", host: "#{host}:#{port}")
        assert body =~ "data-phx-session", "expected the chat page on #{host}"
      end
    end

    test "a page whose name was pointed at this machine gets 403", %{port: port} do
      for host <- ["evil.example", "localhost.evil.example", "127.0.0.1.nip.io", "localhost."] do
        assert {403, _headers, body} = get(port, "/", host: "#{host}:#{port}")
        assert body =~ "own address", "expected the host refusal for #{host}"
      end
    end

    test "the page tells the browser no other site may frame it", %{port: port} do
      assert {200, headers, _} = get(port, "/", host: "localhost:#{port}")
      assert header(headers, "content-security-policy") == "frame-ancestors 'self'"
    end

    test "the assets refuse a foreign name too", %{port: port} do
      assert {200, _, _} = get(port, "/assets/phoenix/phoenix.mjs", host: "localhost:#{port}")

      assert {403, _, _} =
               get(port, "/assets/phoenix/phoenix.mjs", host: "evil.example:#{port}")
    end

    test "a script on another site gets 403; a link the developer follows from it loads",
         %{port: port} do
      for site <- ["cross-site", "same-site"] do
        assert {403, _, body} =
                 get(port, "/",
                   host: "localhost:#{port}",
                   headers: [
                     {"sec-fetch-site", site},
                     {"sec-fetch-mode", "no-cors"},
                     {"sec-fetch-dest", "script"}
                   ]
                 )

        assert body =~ "another site"
      end

      assert {403, _, _} =
               get(port, "/",
                 host: "localhost:#{port}",
                 headers: [
                   {"sec-fetch-site", "cross-site"},
                   {"sec-fetch-mode", "navigate"},
                   {"sec-fetch-dest", "iframe"}
                 ]
               )

      assert {200, _, _} =
               get(port, "/",
                 host: "localhost:#{port}",
                 headers: [
                   {"sec-fetch-site", "cross-site"},
                   {"sec-fetch-mode", "navigate"},
                   {"sec-fetch-dest", "document"}
                 ]
               )

      assert {200, _, _} =
               get(port, "/",
                 host: "localhost:#{port}",
                 headers: [{"sec-fetch-site", "same-origin"}, {"sec-fetch-mode", "cors"}]
               )

      assert {200, _, _} =
               request(port, "HEAD", "/assets/phoenix/phoenix.mjs",
                 host: "localhost:#{port}",
                 headers: [
                   {"sec-fetch-site", "cross-site"},
                   {"sec-fetch-mode", "navigate"},
                   {"sec-fetch-dest", "document"}
                 ]
               )
    end
  end

  describe "the websocket" do
    test "with no host policy set, every origin is refused", %{port: port} do
      Application.delete_env(:ex_athena, Module.concat(ExAthena.Web, HostGuard))

      assert {403, _} =
               upgrade(port, host: "localhost:#{port}", origin: "http://localhost:#{port}")
    end

    test "the developer's own page connects", %{port: port} do
      for host <- ["localhost", "127.0.0.1", "[::1]"] do
        assert {101, _} = upgrade(port, host: "#{host}:#{port}", origin: "http://#{host}:#{port}")
      end
    end

    test "a rebound name with an origin that matches it gets 403", %{port: port} do
      assert {403, _} =
               upgrade(port,
                 host: "evil.example:#{port}",
                 origin: "http://evil.example:#{port}"
               )
    end

    test "another site, another local port, an https origin and a null origin get 403",
         %{port: port} do
      for origin <- [
            "http://evil.example",
            "http://localhost:#{port + 1}",
            "https://localhost:#{port}",
            "http://localhost.evil.example:#{port}",
            "null"
          ] do
        assert {403, _} = upgrade(port, host: "localhost:#{port}", origin: origin),
               "expected #{origin} to be refused"
      end
    end
  end

  # The terminal and every other action run as events on this socket. A socket
  # whose CSRF token does not match the session cookie gets no session, and
  # LiveView then refuses the join as "stale" (the page reloads).
  for {label, argv} <- [{"on the default address", []}, {"with a token", ["--token", "sesame"]}] do
    describe "the chat's events (CSRF), #{label}" do
      @describetag argv: argv

      test "the developer's page joins the chat with its CSRF token", %{port: port} do
        page = open_page(port)

        assert %{"status" => "ok"} = join(port, page, csrf: page.csrf)
      end

      test "a socket with the session cookie but no CSRF token is refused", %{port: port} do
        page = open_page(port)

        assert %{"status" => "error", "response" => %{"reason" => "stale"}} =
                 join(port, page, csrf: nil)
      end

      test "a socket on a rebound name is refused even with a local origin", %{port: port} do
        # No browser sends this pair; the socket's own host check stops it.
        page = open_page(port)

        assert %{"status" => "error", "response" => %{"redirect" => %{"to" => "/"}}} =
                 join(port, %{page | host: "evil.example:#{port}"},
                   csrf: page.csrf,
                   origin: "http://localhost:#{port}"
                 )
      end

      test "a socket with the session cookie and another CSRF token is refused",
           %{port: port} do
        page = open_page(port)
        forged = Plug.CSRFProtection.get_csrf_token()

        assert %{"status" => "error", "response" => %{"reason" => "stale"}} =
                 join(port, page, csrf: forged)
      end
    end
  end

  describe "the tokened link, with a token" do
    @describetag argv: ["--token", "sesame"]

    test "the tokened link on localhost sets the session and drops the token", %{port: port} do
      assert {302, headers, _} = get(port, "/c/abc?token=sesame", host: "localhost:#{port}")
      assert header(headers, "location") == "/c/abc"
      assert cookie(headers)
    end

    test "the tokened link on a rebound name gets the host refusal, not the session", %{
      port: port
    } do
      assert {403, _, body} = get(port, "/?token=sesame", host: "evil.example:#{port}")
      assert body =~ "own address"
    end
  end

  describe "other bind addresses" do
    # These addresses are not this machine's, so the endpoint runs in process
    # with the config the task builds, minus the listener.
    @describetag serve: false

    setup %{settings: settings} do
      Web.configure(settings)
      config = Application.fetch_env!(:ex_athena, Endpoint)
      Application.put_env(:ex_athena, Endpoint, Keyword.put(config, :server, false))
      start_supervised!(Endpoint)
      :ok
    end

    @tag argv: ["--host", "192.168.1.50"]
    test "--host answers on its own address and the local names", %{settings: settings} do
      assert page_status("192.168.1.50") == 200
      assert page_status("localhost") == 200
      assert page_status("192.168.1.51") == 403
      assert page_status("evil.example") == 403

      assert origin_status("http://192.168.1.50:#{settings.port}") == :allowed
      assert origin_status("http://evil.example:#{settings.port}") == 403
    end

    @tag argv: ["--lan"]
    test "--lan answers on each address the machine holds, never on a name",
         %{settings: settings} do
      {:ok, ifaddrs} = :inet.getifaddrs()
      addresses = for {_name, opts} <- ifaddrs, {:addr, ip} <- opts, do: ip
      assert addresses != []

      for ip <- addresses do
        host = ip |> :inet.ntoa() |> to_string()
        assert page_status(host) == 200, "expected #{host} to load"
        assert origin_status("http://#{uri_host(ip, host)}:#{settings.port}") == :allowed
      end

      assert page_status("203.0.113.9") == 403
      assert page_status("evil.example") == 403
      assert origin_status("http://evil.example:#{settings.port}") == 403
    end
  end

  defp page_status(host) do
    # A link is set with an access token on these binds; the host check runs
    # before it, and a token only matters once the host is allowed.
    conn =
      Plug.Test.conn(:get, "/?token=#{Application.get_env(:ex_athena, Auth)[:token]}")
      |> Map.put(:host, host)
      |> Endpoint.call([])

    if conn.status == 302, do: 200, else: conn.status
  end

  defp origin_status(origin) do
    conn =
      Plug.Test.conn(:get, "/live/websocket")
      |> Plug.Conn.put_req_header("origin", origin)
      |> Transport.check_origin(Phoenix.LiveView.Socket, Endpoint, [])

    if conn.halted, do: conn.status, else: :allowed
  end

  defp uri_host(ip, host) when tuple_size(ip) == 8, do: "[#{host}]"
  defp uri_host(_ip, host), do: host

  # ── raw HTTP ──────────────────────────────────────────────────────────────

  defp free_port do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    :ok = :gen_tcp.close(listen)
    port
  end

  defp get(port, path, opts), do: request(port, "GET", path, opts)

  defp request(port, method, path, opts) do
    headers = [{"host", opts[:host]}, {"connection", "close"} | Keyword.get(opts, :headers, [])]
    socket = send_request(port, method, path, headers)
    {status, resp_headers, rest} = read_head(socket)
    body = read_all(socket, rest)
    :gen_tcp.close(socket)
    {status, resp_headers, body}
  end

  defp upgrade(port, opts) do
    socket = open_websocket(port, "/live/websocket?vsn=2.0.0", opts)
    {status, headers, _rest} = read_head(socket)
    :gen_tcp.close(socket)
    {status, headers}
  end

  defp open_websocket(port, path, opts) do
    headers =
      [
        {"host", opts[:host]},
        {"origin", opts[:origin]},
        {"upgrade", "websocket"},
        {"connection", "Upgrade"},
        {"sec-websocket-version", "13"},
        {"sec-websocket-key", Base.encode64(:crypto.strong_rand_bytes(16))}
      ] ++ Keyword.get(opts, :headers, [])

    send_request(port, "GET", path, headers)
  end

  defp send_request(port, method, path, headers) do
    {:ok, socket} =
      :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], 5_000)

    lines = for {k, v} <- headers, v != nil, do: "#{k}: #{v}\r\n"
    :ok = :gen_tcp.send(socket, ["#{method} #{path} HTTP/1.1\r\n", lines, "\r\n"])
    socket
  end

  defp read_head(socket, acc \\ "") do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        [status_line | header_lines] = String.split(head, "\r\n")
        [_, code | _] = String.split(status_line, " ")

        headers =
          for line <- header_lines do
            [k, v] = String.split(line, ":", parts: 2)
            {String.downcase(k), String.trim(v)}
          end

        {String.to_integer(code), headers, rest}

      [_] ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        read_head(socket, acc <> data)
    end
  end

  defp read_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> read_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp cookie(headers) do
    case header(headers, "set-cookie") do
      nil -> nil
      value -> value |> String.split(";") |> hd()
    end
  end

  defp header(headers, name) do
    Enum.find_value(headers, fn {k, v} -> k == name && v end)
  end

  # ── the developer's page and its socket ───────────────────────────────────

  # Opens the tokened link as the startup banner prints it, follows the
  # redirect with the cookie it set, and reads what the page hands its socket.
  defp open_page(port) do
    host = "localhost:#{port}"

    cookie =
      case Application.get_env(:ex_athena, Auth)[:token] do
        nil ->
          nil

        token ->
          {302, headers, _} = get(port, "/?token=#{token}", host: host)
          cookie(headers)
      end

    {200, headers, body} =
      get(port, "/", host: host, headers: if(cookie, do: [{"cookie", cookie}], else: []))

    # The page stores its CSRF token in the session, so the cookie it sets is
    # the one its socket must carry.
    cookie = cookie(headers) || cookie

    [_, csrf] = Regex.run(~r/name="csrf-token" content="([^"]+)"/, body)
    [_, id] = Regex.run(~r/id="(phx-[^"]+)"[^>]*data-phx-main/, body)
    [_, session] = Regex.run(~r/data-phx-session="([^"]+)"/, body)
    [_, static] = Regex.run(~r/data-phx-static="([^"]+)"/, body)

    %{host: host, cookie: cookie, csrf: csrf, id: id, session: session, static: static}
  end

  defp join(port, page, opts) do
    csrf = opts[:csrf]

    query =
      URI.encode_query(
        Enum.reject([{"_csrf_token", csrf}, {"vsn", "2.0.0"}], &is_nil(elem(&1, 1)))
      )

    socket =
      open_websocket(port, "/live/websocket?" <> query,
        host: page.host,
        origin: Keyword.get(opts, :origin, "http://#{page.host}"),
        headers: [{"cookie", page.cookie}]
      )

    {101, _, rest} = read_head(socket)

    message = [
      "1",
      "1",
      "lv:#{page.id}",
      "phx_join",
      %{
        "url" => "http://#{page.host}/",
        "params" => %{"_csrf_token" => csrf, "_mounts" => 0},
        "session" => page.session,
        "static" => page.static
      }
    ]

    :ok = :gen_tcp.send(socket, client_frame(Jason.encode!(message)))
    reply = read_reply(socket, rest)
    :gen_tcp.close(socket)
    reply
  end

  # A client frame: FIN + text opcode, masked as RFC 6455 requires.
  defp client_frame(payload) do
    mask = :crypto.strong_rand_bytes(4)
    size = byte_size(payload)

    length =
      cond do
        size < 126 -> <<1::1, size::7>>
        size < 65_536 -> <<1::1, 126::7, size::16>>
        true -> <<1::1, 127::7, size::64>>
      end

    <<0x81, length::binary, mask::binary, mask_payload(payload, mask)::binary>>
  end

  defp mask_payload(payload, <<a, b, c, d>>) do
    keys = {a, b, c, d}

    payload
    |> :binary.bin_to_list()
    |> Enum.with_index()
    |> Enum.map(fn {byte, i} -> Bitwise.bxor(byte, elem(keys, rem(i, 4))) end)
    |> :binary.list_to_bin()
  end

  # Reads server frames until the reply to our join arrives.
  defp read_reply(socket, buffer) do
    case parse_frame(buffer) do
      {:ok, payload, rest} ->
        case Jason.decode!(payload) do
          ["1", "1", _topic, "phx_reply", reply] -> reply
          _other -> read_reply(socket, rest)
        end

      :more ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        read_reply(socket, buffer <> data)
    end
  end

  defp parse_frame(<<_fin_op, 0::1, 127::7, size::64, payload::binary-size(size), rest::binary>>),
    do: {:ok, payload, rest}

  defp parse_frame(<<_fin_op, 0::1, 126::7, size::16, payload::binary-size(size), rest::binary>>),
    do: {:ok, payload, rest}

  defp parse_frame(<<_fin_op, 0::1, size::7, payload::binary-size(size), rest::binary>>)
       when size < 126,
       do: {:ok, payload, rest}

  defp parse_frame(_incomplete), do: :more
end
