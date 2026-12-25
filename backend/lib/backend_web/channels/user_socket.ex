defmodule BackendWeb.UserSocket do
  use Phoenix.Socket
  use BackendWeb.SocketTransfer

  alias Backend.Accounts
  alias BackendWeb.SessionSocket

  channel "agent_session:*", BackendWeb.AgentSessionChannel
  channel "conversation:*", BackendWeb.ConversationChannel
  channel "page:*", BackendWeb.PageChannel
  channel "workspace:*", BackendWeb.WorkspaceChannel

  @impl true
  def connect(%{"token" => token}, socket, _connect_info) when is_binary(token) do
    case Accounts.get_workspace_user_and_session_token_hash(token) do
      nil ->
        :error

      {user, token_hash} ->
        {:ok,
         socket
         |> assign(:current_user, user)
         |> assign(:session_token, token)
         |> assign(:session_token_hash, token_hash)}
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: SessionSocket.id_from_token_hash(socket.assigns.session_token_hash)
end
