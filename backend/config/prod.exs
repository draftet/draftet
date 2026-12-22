import Config

# HTTPS redirection and HSTS are applied at runtime by `BackendWeb.Plugs.ForceSSL`
# whenever `PUBLIC_URL` uses `https://`.

# Configure Swoosh API Client
config :swoosh, api_client: Swoosh.ApiClient.Req

# Disable Swoosh Local Memory Storage
config :swoosh, local: false

# Do not print debug messages in production
config :logger, level: :info

# Runtime production configuration, including reading
# of environment variables, is done on config/runtime.exs.
