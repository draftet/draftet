defmodule BackendWeb.AgentSocket do
  @moduledoc """
  The socket of a program acting as an agent, with its access token (`token`); its events and
  writes go through `BackendWeb.AgentChannel`. Revoking the connection closes it
  (`agent_grant:<id>`), and so do its token expiring and the agent being deactivated
  (`BackendWeb.AgentChannel`).
  """
  use Phoenix.Socket

  alias Backend.Agents.OAuth

  channel "agent", BackendWeb.AgentChannel

  @impl true
  def connect(%{"token" => token}, socket, _connect_info) do
    case OAuth.verify_access_token(token) do
      {:ok, %{grant: grant, agent: agent, user: user, expires_at: expires_at}} ->
        {:ok,
         socket
         |> assign(:agent, agent)
         |> assign(:agent_user, user)
         |> assign(:grant, grant)
         |> assign(:expires_at, expires_at)}

      {:error, _} ->
        :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "agent_grant:#{socket.assigns.grant.id}"
end
