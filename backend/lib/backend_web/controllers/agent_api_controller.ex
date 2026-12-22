defmodule BackendWeb.AgentApiController do
  @moduledoc """
  The agent API: what a program acting as an agent calls, with its
  access token (`BackendWeb.AgentApiAuth`). The agent socket (`BackendWeb.AgentChannel`) takes the
  same writes.
  """
  use BackendWeb, :controller

  alias Backend.Agents
  alias Backend.Agents.Delivery

  def me(conn, _params) do
    {:ok, agent} = Agents.get_agent(conn.assigns.agent.workspace_id, conn.assigns.agent.id)
    workspace = Backend.Workspaces.get_workspace!(agent.workspace_id)

    json(conn, %{
      agent: Agents.serialize_agent(agent),
      workspace: %{id: workspace.id, name: workspace.name}
    })
  end

  # With the messages each waits to be taken (`queue`).
  def sessions(conn, _params) do
    sessions =
      for session <- Agents.active_agent_sessions(conn.assigns.agent) do
        session
        |> Agents.serialize_agent_session()
        |> Map.put(:queue, Agents.agent_queue(session))
      end

    json(conn, %{sessions: sessions})
  end

  def show(conn, %{"id" => id}) do
    case Agents.agent_session(conn.assigns.agent, id) do
      {:ok, session} ->
        json(conn, %{
          session: Agents.serialize_agent_session(session),
          activities:
            session |> Agents.list_activities() |> Enum.map(&Agents.serialize_activity/1)
        })

      error ->
        respond(error, conn)
    end
  end

  def create(conn, params) do
    Agents.start_agent_session(conn.assigns.agent, params)
    |> session_response(conn)
  end

  def update(conn, %{"id" => id} = params) do
    Agents.update_agent_session(conn.assigns.agent, id, params)
    |> session_response(conn)
  end

  def put_activity(conn, %{"session_id" => session_id, "id" => id} = params) do
    case Agents.put_agent_activity(conn.assigns.agent, session_id, id, params) do
      {:ok, activity} -> json(conn, %{activity: Agents.serialize_activity(activity)})
      error -> respond(error, conn)
    end
  end

  def stream(conn, %{"session_id" => session_id, "id" => id} = params) do
    Agents.stream_agent_activity(conn.assigns.agent, session_id, id, params)
    |> respond(conn)
  end

  def ack(conn, %{"sequence" => sequence}) when is_integer(sequence) do
    Delivery.ack(conn.assigns.agent.id, sequence) |> respond(conn)
  end

  def ack(conn, _params), do: respond({:error, :invalid_sequence}, conn)

  defp session_response({:ok, session}, conn),
    do: json(conn, %{session: Agents.serialize_agent_session(session)})

  defp session_response(error, conn), do: respond(error, conn)

  defp respond(:ok, conn), do: json(conn, %{status: "ok"})

  defp respond({:error, :not_found}, conn),
    do: conn |> put_status(404) |> json(%{error: "not_found"})

  defp respond({:error, reason}, conn) when is_atom(reason),
    do: conn |> put_status(422) |> json(%{error: Atom.to_string(reason)})

  defp respond({:error, %Ecto.Changeset{}}, conn),
    do: conn |> put_status(422) |> json(%{error: "invalid"})
end
