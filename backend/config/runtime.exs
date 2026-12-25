import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/backend start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :backend, BackendWeb.Endpoint, server: true
end

config :backend, BackendWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# The address Phoenix listens on, e.g. "0.0.0.0" to be reachable from other machines.
if http_ip = System.get_env("HTTP_IP") do
  {:ok, ip} = http_ip |> String.to_charlist() |> :inet.parse_address()
  config :backend, BackendWeb.Endpoint, http: [ip: ip]
end

default_frontend_url = if config_env() == :dev, do: "http://127.0.0.1:5173/", else: "/"
config :backend, :frontend_url, System.get_env("FRONTEND_URL", default_frontend_url)

default_public_url = if config_env() == :prod, do: nil, else: "http://localhost:4000"
public_url = System.get_env("PUBLIC_URL") || default_public_url

if public_url do
  config :backend, :public_url, String.trim_trailing(public_url, "/")
end

if System.get_env("OIDC_ALLOW_LOCALHOST_HTTP") in ~w(true 1) do
  config :backend, :oidc_allow_localhost_http, true
end

if System.get_env("OIDC_ALLOW_PRIVATE_IPS") in ~w(true 1) do
  config :backend, :oidc_allow_private_ips, true
end

if config_env() != :test do
  registration_default = if config_env() == :prod, do: "first_only", else: "open"

  registration_mode =
    case System.get_env("WORKSPACE_REGISTRATION", registration_default)
         |> String.trim()
         |> String.downcase() do
      "" ->
        if config_env() == :prod, do: :first_only, else: :open

      "open" ->
        :open

      "closed" ->
        :closed

      "first_only" ->
        :first_only

      other ->
        raise ArgumentError,
              "invalid WORKSPACE_REGISTRATION #{inspect(other)}; expected open, first_only, or closed"
    end

  config :backend, :workspace_registration, registration_mode
end

if config_env() != :test do
  case System.get_env("SEARCH_BACKEND", "postgres") |> String.downcase() do
    "meilisearch" ->
      config :backend, Backend.Search, backend: Backend.Search.Meilisearch

      config :backend, Backend.Search.Meilisearch,
        url: System.get_env("MEILISEARCH_URL", "http://127.0.0.1:7700"),
        api_key: System.get_env("MEILISEARCH_API_KEY"),
        index: System.get_env("MEILISEARCH_INDEX", "draftet_search"),
        wait_tasks: System.get_env("MEILISEARCH_WAIT_TASKS") in ~w(true 1)

    _ ->
      config :backend, Backend.Search, backend: Backend.Search.Postgres
  end
end

if config_env() != :test do
  file_max_upload_bytes =
    case System.get_env("FILE_MAX_UPLOAD_BYTES") do
      raw when is_binary(raw) and raw != "" -> String.to_integer(raw)
      _ -> nil
    end

  extra_storage_opts =
    if file_max_upload_bytes, do: [max_upload_bytes: file_max_upload_bytes], else: []

  case System.get_env("FILE_STORAGE_BACKEND", "local") |> String.downcase() do
    "s3" ->
      config :backend, Backend.Files.Storage,
        [
          backend: Backend.Files.Storage.S3,
          bucket: System.fetch_env!("S3_BUCKET"),
          region: System.get_env("S3_REGION", "auto"),
          endpoint: System.get_env("S3_ENDPOINT"),
          public_endpoint: System.get_env("S3_PUBLIC_ENDPOINT"),
          access_key_id: System.fetch_env!("S3_ACCESS_KEY_ID"),
          secret_access_key: System.fetch_env!("S3_SECRET_ACCESS_KEY"),
          session_token: System.get_env("S3_SESSION_TOKEN") || System.get_env("AWS_SESSION_TOKEN"),
          path_style: System.get_env("S3_PATH_STYLE", "true") in ~w(true 1)
        ] ++ extra_storage_opts

    _ ->
      config :backend, Backend.Files.Storage,
        [
          backend: Backend.Files.Storage.Local,
          root: System.get_env("FILE_STORAGE_PATH", Path.expand("storage"))
        ] ++ extra_storage_opts
  end

  runner_urls =
    case System.get_env("FUNCTION_RUNNER_URLS") do
      raw when is_binary(raw) and raw != "" ->
        raw |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

      _ ->
        case System.get_env("FUNCTION_RUNNER_URL") do
          raw when is_binary(raw) and raw != "" -> [String.trim(raw)]
          _ -> []
        end
    end

  runner_dns =
    case System.get_env("FUNCTION_RUNNER_DNS") do
      raw when is_binary(raw) and raw != "" -> String.trim(raw)
      _ -> nil
    end

  runner_token =
    case System.get_env("FUNCTION_RUNNER_TOKEN") do
      raw when is_binary(raw) and raw != "" -> String.trim(raw)
      _ -> nil
    end

  runner_opts =
    []
    |> then(fn opts -> if runner_urls != [], do: Keyword.put(opts, :urls, runner_urls), else: opts end)
    |> then(fn opts -> if runner_dns, do: Keyword.put(opts, :dns, runner_dns), else: opts end)
    |> then(fn opts -> if runner_token, do: Keyword.put(opts, :token, runner_token), else: opts end)
    |> then(fn opts ->
      if config_env() == :prod, do: Keyword.put(opts, :managed_socket, false), else: opts
    end)

  if runner_opts != [] do
    config :backend, Backend.Functions, runner_opts
  end
end

# Monitoring (`Backend.Monitoring`).
if System.get_env("LOG_FORMAT") == "json" do
  config :logger, :default_handler,
    formatter:
      LoggerJSON.Formatters.Basic.new(
        metadata: [:request_id, :workspace_id, :user_id, :job, :app_id, :app_function]
      )
end

metrics_token = String.trim(System.get_env("METRICS_TOKEN", ""))
if metrics_token != "", do: config(:backend, :metrics_token, metrics_token)

if System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT", "") != "" and config_env() != :test do
  config :opentelemetry,
    sdk_disabled: false,
    span_processor: :batch,
    traces_exporter: :otlp,
    # Spans that don't fit are dropped silently: one edit has around 70, the default is 2,048.
    bsp_max_queue_size: 20_000,
    bsp_scheduled_delay_ms: 1_000

  config :opentelemetry_exporter, otlp_protocol: :http_protobuf
end

if cell_secret = System.get_env("CELL_CONTROL_SECRET") do
  trimmed = String.trim(cell_secret)

  if trimmed != "" do
    config :backend, :cell_control_secret, trimmed
  end
end

if config_env() != :test do
  push_opts =
    [
      relay_url: System.get_env("PUSH_RELAY_URL", "http://127.0.0.1:4100"),
      relay_auth_token: System.get_env("PUSH_RELAY_AUTH_TOKEN"),
      vapid_public_key: System.get_env("WEB_PUSH_VAPID_PUBLIC_KEY"),
      vapid_private_key: System.get_env("WEB_PUSH_VAPID_PRIVATE_KEY"),
      vapid_subject: System.get_env("WEB_PUSH_VAPID_SUBJECT")
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)

  config :backend, Backend.Notifications.Push, push_opts
end

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :backend, BackendWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Gettext translations
        ~r"priv/gettext/.*\.po$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/backend_web/router\.ex$"E,
        ~r"lib/backend_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :backend, Backend.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  resolved_public_url =
    case public_url do
      url when is_binary(url) and url != "" ->
        String.trim_trailing(url, "/")

      _ ->
        "https://#{System.get_env("PHX_HOST") || "localhost"}"
    end

  parsed_public = URI.parse(resolved_public_url)
  scheme = parsed_public.scheme || "https"
  host = System.get_env("PHX_HOST") || parsed_public.host || "localhost"
  default_port = if scheme == "https", do: 443, else: 80
  url_port = parsed_public.port || default_port

  config :backend, :public_url, resolved_public_url

  force_ssl =
    case System.get_env("FORCE_SSL") do
      "false" -> false
      "0" -> false
      "true" -> true
      "1" -> true
      _ -> scheme == "https"
    end

  config :backend, :force_ssl, force_ssl

  config :backend, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  origin_entries =
    [
      "//#{host}",
      if(url_port not in [80, 443], do: "//#{host}:#{url_port}"),
      "capacitor://localhost",
      "https://localhost"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()

  config :backend, BackendWeb.Endpoint,
    url: [host: host, port: url_port, scheme: scheme],
    # The mobile app's origins, as in BackendWeb.AppOrigins.
    check_origin: origin_entries,
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :backend, BackendWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :backend, BackendWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Here is an example configuration for Mailgun:
  #
  #     config :backend, Backend.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # Most non-SMTP adapters require an API client. Swoosh supports Req, Hackney,
  # and Finch out-of-the-box. This configuration is typically done at
  # compile-time in your config/prod.exs:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # See https://swoosh.hexdocs.pm/Swoosh.html#module-installation for details.
end
