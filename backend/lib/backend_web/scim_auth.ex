defmodule BackendWeb.ScimAuth do
  import Plug.Conn

  alias Backend.Accounts.{AuthenticationRateLimit, SCIM}
  alias BackendWeb.AuthenticationRateLimit, as: WebRateLimit

  @scim_content_type "application/scim+json"
  @error_schema "urn:ietf:params:scim:api:messages:2.0:Error"

  def init(opts), do: opts

  def call(conn, _opts) do
    ip = WebRateLimit.client_ip(conn)

    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, workspace, scim_token} <- SCIM.authenticate_token(String.trim(token)) do
      case AuthenticationRateLimit.check("scim_api", {ip, workspace.id}, 300, 60) do
        :ok ->
          conn
          |> assign(:scim_workspace, workspace)
          |> assign(:scim_token, scim_token)

        {:error, {:rate_limited, retry_after}} ->
          rate_limited(conn, retry_after)
      end
    else
      _ ->
        case AuthenticationRateLimit.check("scim_auth_failed", {ip, "all"}, 30, 300) do
          :ok ->
            unauthorized(conn)

          {:error, {:rate_limited, retry_after}} ->
            rate_limited(conn, retry_after)
        end
    end
  end

  defp unauthorized(conn) do
    body =
      Jason.encode!(%{
        "schemas" => [@error_schema],
        "status" => "401",
        "detail" => "Invalid or missing SCIM bearer token"
      })

    conn
    |> put_resp_content_type(@scim_content_type)
    |> send_resp(401, body)
    |> halt()
  end

  defp rate_limited(conn, retry_after) do
    body =
      Jason.encode!(%{
        "schemas" => [@error_schema],
        "status" => "429",
        "detail" => "Too many SCIM requests. Retry after #{retry_after} seconds."
      })

    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after))
    |> put_resp_content_type(@scim_content_type)
    |> send_resp(429, body)
    |> halt()
  end
end
