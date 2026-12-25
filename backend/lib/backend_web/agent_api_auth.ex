defmodule BackendWeb.AgentApiAuth do
  @moduledoc """
  Authenticates the agent API with an access token (`Backend.Agents.OAuth`): assigns the agent,
  its user and the connection. Without one it answers 401 pointing to Draftet's OAuth metadata, as MCP
  clients expect.
  """
  import Plug.Conn

  alias Backend.Agents.OAuth

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, %{grant: grant, agent: agent, user: user}} <- OAuth.verify_access_token(token) do
      Backend.Monitoring.identify(user)

      conn
      |> assign(:agent, agent)
      |> assign(:agent_user, user)
      |> assign(:agent_grant, grant)
    else
      _ ->
        metadata =
          BackendWeb.OAuthController.public_url() <> "/.well-known/oauth-protected-resource"

        conn
        |> put_resp_header("www-authenticate", ~s(Bearer resource_metadata="#{metadata}"))
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(%{error: "invalid_token"}))
        |> halt()
    end
  end
end
