defmodule BackendWeb.Plugs.DynamicSession do
  @moduledoc """
  Wraps `Plug.Session` so the session cookie automatically carries the `Secure` attribute
  whenever the request arrives over HTTPS or `PUBLIC_URL` is configured with `https://`
  (covering TLS-terminating reverse proxies), while remaining usable over local HTTP dev/test.
  """
  @behaviour Plug

  @impl true
  def init(opts) do
    %{
      http: Plug.Session.init(Keyword.put(opts, :secure, false)),
      https: Plug.Session.init(Keyword.put(opts, :secure, true))
    }
  end

  @impl true
  def call(conn, %{http: http_opts, https: https_opts}) do
    if secure_transport?(conn) do
      Plug.Session.call(conn, https_opts)
    else
      Plug.Session.call(conn, http_opts)
    end
  end

  defp secure_transport?(%Plug.Conn{scheme: :https}), do: true

  defp secure_transport?(_conn) do
    case Application.get_env(:backend, :public_url) do
      "https://" <> _ -> true
      _ -> false
    end
  end
end
