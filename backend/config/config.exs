# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :syn, scopes: [:workspace_dispatchers, :live_query_owners, :live_query_nodes, :user_clients]

config :backend,
  ecto_repos: [Backend.Repo],
  generators: [timestamp_type: :utc_datetime],
  public_url: "http://localhost:4000",
  workspace_registration: :open,
  oidc_allow_localhost_http: false,
  oidc_allow_private_ips: false

config :backend,
  workspace_delivery_scan_interval: 30_000,
  workspace_delivery_lease_ms: 15_000,
  workspace_delivery_renew_ms: 5_000,
  workspace_delivery_idle_ms: 60_000,
  workspace_session_ttl_ms: 120_000,
  workspace_session_buffer_size: 500

# How much history a workspace keeps unless it sets its own values
# (`Backend.Workspaces.HistorySettings`).
config :backend, Backend.Workspaces.HistorySettings,
  text_history_window_seconds: 60 * 60,
  text_state_max_bytes: 64 * 1024,
  history_window_days: 30

# The transaction log only serves saving and delivering changes; page history is kept separately.
config :backend, transaction_log_retention_days: 7

# How long devices learn exactly which pages they lost; those away longer load everything again.
config :backend, page_access_loss_retention_days: 30

config :backend, Backend.Files.Storage,
  backend: Backend.Files.Storage.Local,
  max_upload_bytes: 100 * 1024 * 1024

config :pbkdf2_elixir, rounds: 600_000

# Configure the endpoint
config :backend, BackendWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: BackendWeb.ErrorHTML, json: BackendWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Backend.PubSub,
  live_view: [signing_salt: "iDtHf5Uz"]

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :backend, Backend.Mailer, adapter: Swoosh.Adapters.Local

# Devices keeping a table catch up from the table change log (`Backend.TableSync`); older
# entries are deleted (`Backend.Tables.Changes.Pruner`).
config :backend, Backend.Tables.Changes,
  retention_hours: 30 * 24,
  prune_interval_ms: 3_600_000

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  backend: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.0",
  backend: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :workspace_id, :user_id, :job, :app_id, :app_function]

# Traces are sent only with OTEL_EXPORTER_OTLP_ENDPOINT set (`runtime.exs`).
config :opentelemetry, sdk_disabled: true, resource: %{service: %{name: "draftet"}}

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason
config :phoenix, :filter_parameters, [
  "password",
  "clientSecret",
  "client_secret",
  "token",
  "uploadToken",
  "code",
  "sso_code",
  "state",
  "nonce",
  "id_token",
  "id_token_hint",
  "logout_token",
  "secret",
  "refresh_token",
  "access_token"
]

# The V8 runner of HTML blocks' functions (`Backend.Functions`), built from `function-runner/`
# with `cargo build --release`; `FUNCTION_RUNNER` points elsewhere.
config :backend, Backend.Functions,
  runner:
    System.get_env("FUNCTION_RUNNER") ||
      Path.expand("../../function-runner/target/release/function-runner", __DIR__)

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
