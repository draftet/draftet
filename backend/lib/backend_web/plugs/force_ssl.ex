defmodule BackendWeb.Plugs.ForceSSL do
  @moduledoc """
  Enforces HTTPS redirection and HSTS at runtime when `:force_ssl` is enabled
  (set automatically in production when `PUBLIC_URL` uses `https://`).
  """

  @behaviour Plug

  @impl true
  def init(_opts) do
    Plug.SSL.init(
      rewrite_on: [:x_forwarded_proto],
      exclude: [
        paths: ["/api/health", "/internal/metrics"],
        hosts: ["localhost", "127.0.0.1"]
      ]
    )
  end

  @impl true
  def call(conn, ssl_opts) do
    if Application.get_env(:backend, :force_ssl, false) do
      Plug.SSL.call(conn, ssl_opts)
    else
      conn
    end
  end
end
