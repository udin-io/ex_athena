if ExAthena.Web.Packages.installed?() do
  defmodule ExAthena.Web.Endpoint do
    use Phoenix.Endpoint, otp_app: :ex_athena

    @session_options [
      store: :cookie,
      key: "_ex_athena_key",
      signing_salt: "ex_athena_web",
      same_site: "Lax"
    ]

    # `:uri` lets ExAthena.Web.HostGuard check the socket's host on mount; the
    # endpoint's check_origin refuses a socket another site's page opens.
    socket "/live", Phoenix.LiveView.Socket,
      websocket: [connect_info: [:uri, session: @session_options]]

    # First, so no asset, page or file answers a name this server was not
    # started on (issue #302). Sockets dispatch before every plug.
    plug ExAthena.Web.HostGuard

    # Serve pre-built ESM files from each package's priv/static so we
    # can use an importmap — no npm or esbuild step required.
    plug Plug.Static,
      at: "/assets/phoenix",
      from: {:phoenix, "priv/static"},
      gzip: false

    plug Plug.Static,
      at: "/assets/phoenix_live_view",
      from: {:phoenix_live_view, "priv/static"},
      gzip: false

    plug Plug.Static,
      at: "/assets",
      from: {:ex_athena, "priv/web/static"},
      gzip: false

    plug Plug.Session, @session_options

    plug ExAthena.Web.Router
  end
end
