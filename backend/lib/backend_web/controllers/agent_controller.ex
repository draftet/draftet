defmodule BackendWeb.AgentController do
  use BackendWeb, :controller

  alias Backend.Agents
  alias Backend.Agents.{OAuth, Triggers}

  def index(conn, _params) do
    user = conn.assigns.current_user

    # What the user may do with each, from its page: edit its description and projects, connect
    # programs.
    agents =
      Backend.Authz.with_cache(fn ->
        list = Agents.list_agents(user)
        serialized = Agents.serialize_agents(list)

        Enum.zip_with(list, serialized, fn agent, data ->
          Map.merge(data, %{
            canEdit: Backend.Authz.can?(user, :edit_content, agent.block),
            canManage: Backend.Authz.can?(user, :manage_resource, agent.block)
          })
        end)
      end)

    json(conn, %{agents: agents})
  end

  def update(conn, %{"id" => id} = params) do
    user = conn.assigns.current_user

    result =
      Agents.update_agent(
        user,
        id,
        Map.take(params, ["description", "instructions", "accessMode"])
      )

    case result do
      {:ok, agent} -> json(conn, %{agent: Agents.serialize_agent(agent)})
      error -> error_response(conn, error)
    end
  end

  @doc "The programs connected as the agent (`Backend.Agents.OAuth`)."
  def connections(conn, %{"agent_id" => agent_id}) do
    case OAuth.list_grants(conn.assigns.current_user, agent_id) do
      {:ok, grants} -> json(conn, %{connections: Enum.map(grants, &OAuth.serialize_grant/1)})
      error -> error_response(conn, error)
    end
  end

  @doc "What the agent reaches on its own (`Backend.Agents.agent_access/2`)."
  def access(conn, %{"agent_id" => agent_id}) do
    case Agents.agent_access(conn.assigns.current_user, agent_id) do
      {:ok, data} -> json(conn, data)
      error -> error_response(conn, error)
    end
  end

  def grant_access(conn, %{"agent_id" => agent_id} = params) do
    case Agents.grant_agent_access(conn.assigns.current_user, agent_id, params) do
      {:ok, data} -> json(conn, data)
      error -> error_response(conn, error)
    end
  end

  def revoke_access(conn, %{"agent_id" => agent_id} = params) do
    case Agents.revoke_agent_access(conn.assigns.current_user, agent_id, params) do
      {:ok, data} -> json(conn, data)
      error -> error_response(conn, error)
    end
  end

  def triggers(conn, %{"agent_id" => agent_id}) do
    case Triggers.list_triggers(conn.assigns.current_user, agent_id) do
      {:ok, triggers} -> json(conn, %{triggers: triggers})
      error -> error_response(conn, error)
    end
  end

  def create_trigger(conn, %{"agent_id" => agent_id} = params) do
    case Triggers.create_trigger(conn.assigns.current_user, agent_id, params) do
      {:ok, trigger} -> json(conn, %{trigger: trigger})
      error -> error_response(conn, error)
    end
  end

  def update_trigger(conn, %{"agent_id" => agent_id, "id" => id} = params) do
    case Triggers.update_trigger(conn.assigns.current_user, agent_id, id, params) do
      {:ok, trigger} -> json(conn, %{trigger: trigger})
      error -> error_response(conn, error)
    end
  end

  def delete_trigger(conn, %{"agent_id" => agent_id, "id" => id}) do
    Triggers.delete_trigger(conn.assigns.current_user, agent_id, id) |> ok_response(conn)
  end

  def revoke_connection(conn, %{"agent_id" => agent_id, "id" => id}) do
    OAuth.revoke_grant(conn.assigns.current_user, agent_id, id) |> ok_response(conn)
  end

  def sessions(conn, params) do
    user = conn.assigns.current_user

    sessions =
      Agents.list_sessions(user,
        agent_id: uuid(params["agentId"]),
        page_id: uuid(params["pageId"])
      )

    json(conn, %{sessions: Enum.map(sessions, &Agents.serialize_session/1)})
  end

  def start(conn, %{"agentId" => agent_id} = params) do
    case Agents.start_session(conn.assigns.current_user, agent_id, params) do
      {:ok, session} -> json(conn, %{session: Agents.serialize_session(session)})
      error -> error_response(conn, error)
    end
  end

  def show(conn, %{"id" => id}) do
    case Agents.fetch_visible_session(conn.assigns.current_user, id) do
      {:ok, session} ->
        access = Agents.session_access(conn.assigns.current_user, session)
        json(conn, Map.put(Agents.session_detail(session), :access, access))

      error ->
        error_response(conn, error)
    end
  end

  @doc "A page the agent showed in the session, as text: the client frames it, sandboxed."
  def html(conn, %{"id" => id, "activity_id" => activity_id}) do
    case Agents.session_html(conn.assigns.current_user, id, activity_id) do
      {:ok, html} -> json(conn, %{html: html})
      error -> error_response(conn, error)
    end
  end

  def message(conn, %{"id" => id} = params) do
    Agents.send_message(conn.assigns.current_user, id, params["text"], params["mode"])
    |> ok_response(conn)
  end

  def remove_message(conn, %{"id" => id, "activity_id" => activity_id}) do
    Agents.remove_message(conn.assigns.current_user, id, activity_id) |> ok_response(conn)
  end

  @doc "The session's owner approves a held message (`approve` true) or cancels it."
  def review(conn, %{"id" => id, "activityId" => activity_id} = params) do
    Agents.review_message(conn.assigns.current_user, id, activity_id, params["approve"] == true)
    |> ok_response(conn)
  end

  def shares(conn, %{"id" => id}) do
    Agents.session_shares(conn.assigns.current_user, id) |> shares_response(conn)
  end

  def share(conn, %{"id" => id} = params) do
    Agents.share_session(conn.assigns.current_user, id, params) |> shares_response(conn)
  end

  def visibility(conn, %{"id" => id, "visibility" => visibility}) do
    Agents.set_visibility(conn.assigns.current_user, id, visibility) |> shares_response(conn)
  end

  def unshare(conn, %{"id" => id, "share_id" => share_id}) do
    Agents.unshare_session(conn.assigns.current_user, id, share_id) |> shares_response(conn)
  end

  defp shares_response({:ok, shares}, conn), do: json(conn, shares)
  defp shares_response(error, conn), do: error_response(conn, error)

  def respond(conn, %{"id" => id, "activityId" => activity_id, "optionId" => option_id}) do
    Agents.respond(conn.assigns.current_user, id, activity_id, option_id)
    |> ok_response(conn)
  end

  def stop(conn, %{"id" => id}) do
    Agents.stop(conn.assigns.current_user, id) |> ok_response(conn)
  end

  def finish(conn, %{"id" => id}) do
    Agents.finish(conn.assigns.current_user, id) |> ok_response(conn)
  end

  defp ok_response(:ok, conn), do: json(conn, %{status: "ok"})
  defp ok_response(error, conn), do: error_response(conn, error)

  defp error_response(conn, {:error, :not_found}),
    do: conn |> put_status(404) |> json(%{error: "Not found"})

  defp error_response(conn, {:error, :forbidden}),
    do: conn |> put_status(403) |> json(%{error: "You aren't allowed to do this"})

  defp error_response(conn, {:error, %Ecto.Changeset{} = changeset}) do
    errors =
      Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)

    conn |> put_status(422) |> json(%{errors: errors})
  end

  defp error_response(conn, {:error, :personal_mode_requires_private_space}),
    do:
      conn
      |> put_status(422)
      |> json(%{
        error: "Personal access modes are only available for agents in your private space"
      })

  defp error_response(conn, {:error, :triggers_require_shared_agent}),
    do:
      conn
      |> put_status(422)
      |> json(%{error: "Triggers are only available for shared team agents"})

  defp error_response(conn, {:error, reason}),
    do:
      conn |> put_status(422) |> json(%{error: reason |> to_string() |> String.replace("_", " ")})

  defp uuid(nil), do: nil

  defp uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> id
      :error -> Ecto.UUID.generate()
    end
  end
end
