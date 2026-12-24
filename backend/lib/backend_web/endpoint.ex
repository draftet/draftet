defmodule BackendWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :backend

  # The session will be stored in the cookie and signed,
  # this means its contents can be read but not tampered with.
  # Set :encryption_salt if you would also like to encrypt it.
  @session_options [
    store: :cookie,
    key: "_draftet_key",
    signing_salt: "0HuowkCY",
    encryption_salt: "dR4ft3tW0rksp4ce",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: [connect_info: [session: @session_options]]

  socket "/agent-socket", BackendWeb.AgentSocket,
    websocket: true,
    longpoll: false

  socket "/socket", BackendWeb.UserSocket,
    websocket: [
      serializer: [
        {Phoenix.Socket.V1.JSONSerializer, "~> 1.0.0"},
        # Before the next one, which would match its clients too.
        {BackendWeb.SocketTransfer.GzipSerializer, "~> 2.0.1"},
        {BackendWeb.SocketTransfer.Serializer, "~> 2.0.0"}
      ]
    ],
    longpoll: false

  plug BackendWeb.Plugs.ForceSSL

  # Serve at "/" the static files from "priv/static" directory.
  #
  # When code reloading is disabled (e.g., in production),
  # the `gzip` option is enabled to serve compressed
  # static files (`file.gz`, made by the Dockerfile).
  plug Plug.Static,
    at: "/",
    from: :backend,
    gzip: not code_reloading?,
    only: BackendWeb.static_paths(),
    headers: {BackendWeb, :static_headers, []},
    raise_on_missing_only: code_reloading?

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
    plug Phoenix.Ecto.CheckRepoStatus, otp_app: :backend
  end

  plug Phoenix.LiveDashboard.RequestLogger,
    param_key: "request_logger",
    cookie_key: "request_logger"

  plug Plug.RequestId

  plug Plug.Telemetry,
    event_prefix: [:phoenix, :endpoint],
    log: {__MODULE__, :log_level, []}

  plug BackendWeb.AppOrigins

  plug BackendWeb.Plugs.ConditionalParsers,
    parsers: [:urlencoded, {:multipart, length: 1_000_000, file_length: 11 * 1024 * 1024}, :json],
    pass: ["*/*"],
    length: 11 * 1024 * 1024,
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug BackendWeb.Plugs.DynamicSession, @session_options
  plug BackendWeb.Router

  @doc false
  def log_level(conn), do: if(Backend.Monitoring.Handlers.polled?(conn), do: false, else: :info)
end
