import Config

config :backend,
  endurant_enabled: false,
  usage_tracker_flush_enabled: false,
  allow_deferred_index_builds_without_endurant: true,
  clear_agent_connections: false,
  workspace_delivery_scan_interval: 0,
  workspace_delivery_direct_events: false,
  oidc_allow_localhost_http: true,
  oidc_allow_private_ips: true

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :backend, Backend.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  # The apps load test (partition "_apps_load") runs on a Postgres of its own
  # (`test/load/apps_load.sh`).
  port: String.to_integer(System.get_env("LOAD_PG_PORT") || "5432"),
  database: "backend_test#{System.get_env("MIX_TEST_PARTITION")}",
  # The messaging and apps load tests (partitions "_msg_load", "_apps_load") share connections
  # like production.
  pool:
    if(System.get_env("MIX_TEST_PARTITION") in ["_msg_load", "_apps_load"],
      do: DBConnection.ConnectionPool,
      else: Ecto.Adapters.SQL.Sandbox
    ),
  # Tests that commit for real (sandbox in :auto mode) hold a connection per process that used
  # one, delivery processes included, until it exits.
  pool_size:
    String.to_integer(
      System.get_env("LOAD_POOL_SIZE") || "#{max(System.schedulers_online() * 2, 10)}"
    ),
  # The table engine load test (partition "_engine_load") holds real connections for minutes.
  ownership_timeout:
    if(System.get_env("MIX_TEST_PARTITION") == "_engine_load", do: :infinity, else: 120_000)

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :backend, BackendWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "EtYoLGt9rzFbggdhU6gdOEqBi/5TYP15/b2qKK786B0tk6vdsTJhgsi9lvyhR9Y3",
  server: false

# In test we don't send emails
config :backend, Backend.Mailer, adapter: Swoosh.Adapters.Test

config :backend, Backend.Files.Storage, root: Path.join(System.tmp_dir!(), "backend-test-files")

config :pbkdf2_elixir, rounds: 1

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

config :backend, :app_blob_gc_grace_seconds, 0
config :backend, :search_ensure_ready_on_boot, false
config :backend, Backend.Search, async_indexing: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true
