defmodule BackendWeb.AuthenticationRateLimit do
  import Plug.Conn
  import Phoenix.Controller

  alias Backend.Accounts.AuthenticationRateLimit

  def check(conn, action, discriminator, limit, window_seconds) do
    key = {client_ip(conn), discriminator}

    case AuthenticationRateLimit.check(action, key, limit, window_seconds) do
      :ok ->
        :ok

      {:error, {:rate_limited, retry_after}} ->
        {:rate_limited,
         conn
         |> put_resp_header("retry-after", Integer.to_string(retry_after))
         |> put_status(:too_many_requests)
         |> json(%{status: "error", error: "rate_limited", retryAfter: retry_after})
         |> halt()}
    end
  end

  def client_ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()
end
