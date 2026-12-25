if ExAthena.Web.Packages.installed?() do
  defmodule ExAthena.Web.HostGuard do
    @moduledoc """
    Keeps other websites out of the web UI (issue #302).

    The UI runs commands as the developer, and on loopback it needs no token, so
    a page in another tab of the same browser must not reach it. Three ways in
    are closed here:

      * **DNS rebinding.** A page on `evil.example` can point its own name at
        127.0.0.1. The browser then treats our server as that page's origin, and
        sends `Host: evil.example`. `call/2` answers only the names this server
        was started on: `localhost`, `127.0.0.1`, `[::1]` and the `--host`
        address, or each address the machine holds on a `--lan` bind. A name is
        never accepted beyond `localhost`, because any other name can be
        rebound.
      * **The websocket.** Plugs do not run on it, so the endpoint's
        `check_origin` calls `origin_allowed?/1`: the origin must be `http` on
        an allowed host and on this server's port. The `on_mount/4` hook checks
        the socket's own host as well.
      * **Requests from another site's page.** The browser marks each request
        with `Sec-Fetch-Site`. A request another site's page makes is refused
        unless it is a plain visit (a link the developer follows), so a page
        cannot load the UI in a frame, a script tag or a fetch.

    The policy lives in `config :ex_athena, ExAthena.Web.HostGuard`, which
    `mix athena.web` sets from its flags (`policy/1`). Unset, only the loopback
    names are allowed and no origin is.
    """

    @behaviour Plug

    import Plug.Conn

    @loopback_ips [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]

    @doc """
    The policy for the task's resolved settings: the names and addresses a
    request may name, whether every address the machine holds counts (a
    wildcard bind), and the port an origin must carry.
    """
    @spec policy(%{
            required(:ip) => :inet.ip_address(),
            required(:port) => pos_integer(),
            optional(atom()) => term()
          }) :: keyword()
    def policy(%{ip: ip, port: port}) do
      wildcard? = ip in [{0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 0}]

      [
        names: ["localhost"],
        ips: Enum.uniq(@loopback_ips ++ if(wildcard?, do: [], else: [ip])),
        interfaces: wildcard?,
        port: port
      ]
    end

    @doc "Whether a request that names `host` may reach the UI."
    @spec allowed_host?(String.t() | nil) :: boolean()
    def allowed_host?(host) when is_binary(host) do
      config = config()
      host = host |> String.downcase() |> String.trim_leading("[") |> String.trim_trailing("]")

      case :inet.parse_strict_address(String.to_charlist(host)) do
        {:ok, ip} -> ip in config[:ips] or (config[:interfaces] and ip in interface_ips())
        {:error, _} -> host in config[:names]
      end
    end

    def allowed_host?(_host), do: false

    @doc """
    The endpoint's `check_origin` callback: a websocket may open only from a
    page this server served, so its origin is `http` on an allowed host and on
    this server's port. A `null` origin (a sandboxed frame, a file) has no host
    and is refused.
    """
    @spec origin_allowed?(URI.t()) :: boolean()
    def origin_allowed?(%URI{scheme: "http", host: host, port: port}) when is_binary(host) do
      expected = config()[:port]
      is_integer(expected) and port == expected and allowed_host?(host)
    end

    def origin_allowed?(_uri), do: false

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      cond do
        not allowed_host?(conn.host) ->
          refuse(conn, "Forbidden: this ExAthena web UI answers only on its own address.\n")

        from_another_site?(conn) and not visit?(conn) ->
          refuse(conn, "Forbidden: another site's page cannot load this ExAthena web UI.\n")

        true ->
          conn
      end
    end

    @doc """
    LiveView `on_mount` hook: refuses a connected mount whose socket named a
    host outside the policy. The plug covers the page; this covers the socket,
    where plugs never run.
    """
    def on_mount(:default, _params, _session, socket) do
      cond do
        not Phoenix.LiveView.connected?(socket) -> {:cont, socket}
        allowed_host?(socket_host(socket)) -> {:cont, socket}
        true -> refuse_mount(socket)
      end
    end

    defp socket_host(socket) do
      case Phoenix.LiveView.get_connect_info(socket, :uri) do
        %URI{host: host} -> host
        _none -> nil
      end
    end

    defp refuse_mount(socket), do: {:halt, Phoenix.LiveView.redirect(socket, to: "/")}

    defp refuse(conn, message) do
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(403, message)
      |> halt()
    end

    # `same-origin` is our own page, `none` is the developer typing the address
    # or opening a bookmark. A browser too old to send the header sends none.
    defp from_another_site?(conn) do
      case get_req_header(conn, "sec-fetch-site") do
        [] -> false
        [site | _] -> site not in ["same-origin", "none"]
      end
    end

    # A link the developer follows from another site loads the page itself, as
    # a top-level GET. A frame, a script, an image or a fetch does not.
    defp visit?(conn) do
      conn.method in ["GET", "HEAD"] and
        get_req_header(conn, "sec-fetch-mode") == ["navigate"] and
        get_req_header(conn, "sec-fetch-dest") in [[], ["document"]]
    end

    # Read on each request, so an address the machine gains after start (a
    # cable plugged in, a new lease) works without a restart.
    defp interface_ips do
      case :inet.getifaddrs() do
        {:ok, ifaddrs} -> for {_name, opts} <- ifaddrs, {:addr, ip} <- opts, do: ip
        {:error, _} -> []
      end
    end

    defp config do
      Keyword.merge(
        [names: ["localhost"], ips: @loopback_ips, interfaces: false, port: nil],
        Application.get_env(:ex_athena, __MODULE__, [])
      )
    end
  end
end
