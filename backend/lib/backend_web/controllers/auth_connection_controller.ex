defmodule BackendWeb.AuthConnectionController do
  use BackendWeb, :controller

  alias Backend.Accounts
  alias Backend.Accounts.{
    AuthenticationConnectionTest,
    AuthenticationPolicy,
    AuthUrls,
    OIDC,
    SCIM,
    WorkspaceUser
  }

  alias Backend.{Authz, Repo, Workspaces}

  def index(conn, %{"workspace_id" => workspace_id}) do
    with {:ok, workspace} <- workspace(conn, workspace_id) do
      counts = OIDC.linked_user_counts(workspace.id)
      mappings_by_connection = OIDC.list_workspace_group_mappings(workspace.id)

      json(conn, %{
        authenticationPolicy: workspace.authentication_policy,
        connections:
          workspace.id
          |> OIDC.list()
          |> Enum.sort_by(&String.downcase(&1.name))
          |> Enum.map(fn connection ->
            serialize_connection(
              connection,
              Map.get(counts, connection.id, 0),
              Map.get(mappings_by_connection, connection.id, [])
            )
          end),
        rolloutSummary: AuthenticationPolicy.sso_rollout_summary(workspace.id),
        scimBaseUrl: SCIM.base_url(),
        scimTokens: Enum.map(SCIM.list_tokens(workspace.id), &SCIM.serialize_token/1)
      })
    else
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def activate(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    transition(conn, workspace_id, id, &OIDC.activate/1)
  end

  def disable(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    transition(conn, workspace_id, id, &OIDC.disable/1)
  end

  def update_policy(conn, %{"workspace_id" => workspace_id, "authenticationPolicy" => policy}) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         {:ok, updated} <- AuthenticationPolicy.update(workspace, policy) do
      json(conn, %{authenticationPolicy: updated.authentication_policy})
    else
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def update_policy(conn, %{"workspace_id" => workspace_id}) do
    with {:ok, _workspace} <- workspace(conn, workspace_id) do
      request_error(conn, :invalid_authentication_policy)
    else
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def create(conn, %{"workspace_id" => workspace_id} = params) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         {:ok, connection} <- OIDC.create(workspace, params) do
      conn
      |> put_status(:created)
      |> json(%{connection: serialize_connection(connection)})
    else
      {:error, %Ecto.Changeset{} = changeset} -> changeset_error(conn, changeset)
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def update(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    transition(conn, workspace_id, id, &OIDC.update(&1, params))
  end

  def delete(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         connection <- OIDC.get!(workspace.id, id),
         {:ok, _connection} <- OIDC.delete(connection) do
      json(conn, %{status: "ok"})
    else
      {:error, reason} -> request_error(conn, reason)
    end
  rescue
    Ecto.NoResultsError -> request_error(conn, :not_found)
  end

  def test(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         connection <- OIDC.get!(workspace.id, id),
         :ok <- OIDC.validate_configuration(connection),
         {token, _test} <-
           AuthenticationConnectionTest.create(connection, conn.assigns.current_user.id) do
      json(conn, %{testUrl: AuthUrls.oidc_test(token)})
    else
      {:error, %Ecto.Changeset{} = changeset} -> changeset_error(conn, changeset)
      {:error, reason} -> request_error(conn, reason)
    end
  rescue
    Ecto.NoResultsError -> request_error(conn, :not_found)
  end

  def member_auth(conn, %{"workspace_id" => workspace_id, "user_id" => user_id}) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         {:ok, target_user} <- workspace_member(workspace.id, user_id) do
      actor = conn.assigns.current_user
      can_manage = can_manage_member_auth?(actor, target_user)
      identities = Accounts.list_auth_identities(target_user.id)
      current_session_id = conn.assigns[:current_session_id]

      sessions =
        target_user.id
        |> Accounts.list_active_sessions()
        |> Enum.map(&Accounts.serialize_session(&1, current_session_id))
        |> Enum.sort_by(fn session -> if(session.current, do: 0, else: 1) end)

      json(conn, %{
        canManage: can_manage,
        identities:
          Enum.map(identities, fn identity ->
            Accounts.serialize_auth_identity(
              identity,
              can_manage and Accounts.can_unlink_identity?(target_user, identity, identities)
            )
          end),
        sessions: sessions
      })
    else
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def unlink_member_identity(conn, %{
        "workspace_id" => workspace_id,
        "user_id" => user_id,
        "identity_id" => identity_id
      }) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         {:ok, target_user} <- workspace_member(workspace.id, user_id),
         :ok <- authorize_member_auth_target(conn.assigns.current_user, target_user),
         {:ok, revoked_sessions} <- Accounts.unlink_auth_identity(target_user, identity_id) do
      json(conn, %{status: "ok", revokedSessions: revoked_sessions})
    else
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def revoke_member_session(conn, %{
        "workspace_id" => workspace_id,
        "user_id" => user_id,
        "session_id" => session_id
      }) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         {:ok, target_user} <- workspace_member(workspace.id, user_id),
         :ok <- authorize_member_auth_target(conn.assigns.current_user, target_user),
         :ok <- Accounts.revoke_session_by_id(target_user.id, session_id) do
      json(conn, %{status: "ok"})
    else
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def revoke_all_member_sessions(conn, %{"workspace_id" => workspace_id, "user_id" => user_id} = params) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         {:ok, target_user} <- workspace_member(workspace.id, user_id),
         :ok <- authorize_member_auth_target(conn.assigns.current_user, target_user) do
      keep_current? =
        params["keepCurrent"] == true and target_user.id == conn.assigns.current_user.id

      opts =
        if keep_current?,
          do: [except_session_id: conn.assigns[:current_session_id]],
          else: []

      {:ok, count} = Accounts.revoke_all_user_sessions(target_user.id, opts)
      json(conn, %{status: "ok", revokedCount: count})
    else
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def create_group_mapping(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         connection <- OIDC.get!(workspace.id, id),
         {:ok, mapping} <- OIDC.create_group_mapping(connection, params) do
      conn
      |> put_status(:created)
      |> json(%{mapping: OIDC.serialize_group_mapping(mapping)})
    else
      {:error, %Ecto.Changeset{} = changeset} -> changeset_error(conn, changeset)
      {:error, reason} -> request_error(conn, reason)
    end
  rescue
    Ecto.NoResultsError -> request_error(conn, :not_found)
    Ecto.Query.CastError -> request_error(conn, :not_found)
  end

  def delete_group_mapping(conn, %{
        "workspace_id" => workspace_id,
        "id" => id,
        "mapping_id" => mapping_id
      }) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         connection <- OIDC.get!(workspace.id, id),
         :ok <- OIDC.delete_group_mapping(connection, mapping_id) do
      json(conn, %{status: "ok"})
    else
      {:error, reason} -> request_error(conn, reason)
    end
  rescue
    Ecto.NoResultsError -> request_error(conn, :not_found)
    Ecto.Query.CastError -> request_error(conn, :not_found)
  end

  def preview_group_mappings(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         connection <- OIDC.get!(workspace.id, id) do
      groups = Map.get(params, "groups", [])
      json(conn, OIDC.preview_group_mappings(connection, groups))
    else
      {:error, reason} -> request_error(conn, reason)
    end
  rescue
    Ecto.NoResultsError -> request_error(conn, :not_found)
    Ecto.Query.CastError -> request_error(conn, :not_found)
  end

  def scim_tokens(conn, %{"workspace_id" => workspace_id}) do
    with {:ok, workspace} <- workspace(conn, workspace_id) do
      json(conn, %{
        scimBaseUrl: SCIM.base_url(),
        tokens: Enum.map(SCIM.list_tokens(workspace.id), &SCIM.serialize_token/1)
      })
    else
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def create_scim_token(conn, %{"workspace_id" => workspace_id} = params) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         {:ok, token, secret} <-
           SCIM.create_token(workspace, params["name"], conn.assigns.current_user.id) do
      conn
      |> put_status(:created)
      |> json(%{token: SCIM.serialize_token(token), secret: secret})
    else
      {:error, %Ecto.Changeset{} = changeset} -> changeset_error(conn, changeset)
      {:error, reason} -> request_error(conn, reason)
    end
  end

  def revoke_scim_token(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         :ok <- SCIM.revoke_token(workspace.id, id) do
      json(conn, %{status: "ok"})
    else
      {:error, reason} -> request_error(conn, reason)
    end
  end

  defp transition(conn, workspace_id, id, action) do
    with {:ok, workspace} <- workspace(conn, workspace_id),
         connection <- OIDC.get!(workspace.id, id),
         {:ok, updated} <- action.(connection) do
      counts = OIDC.linked_user_counts(workspace.id)
      mappings = OIDC.list_group_mappings(updated.id)

      json(conn, %{
        connection: serialize_connection(updated, Map.get(counts, updated.id, 0), mappings)
      })
    else
      {:error, %Ecto.Changeset{} = changeset} -> changeset_error(conn, changeset)
      {:error, reason} -> request_error(conn, reason)
    end
  rescue
    Ecto.NoResultsError -> request_error(conn, :not_found)
    Ecto.Query.CastError -> request_error(conn, :not_found)
  end

  defp workspace(conn, workspace_id) do
    workspace = Workspaces.get_workspace!(workspace_id)

    if Authz.can?(conn.assigns.current_user, :manage_workspace, workspace),
      do: {:ok, workspace},
      else: {:error, :forbidden}
  rescue
    Ecto.NoResultsError -> {:error, :not_found}
    Ecto.Query.CastError -> {:error, :not_found}
  end

  defp workspace_member(workspace_id, user_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(user_id),
         %WorkspaceUser{} = user <-
           Repo.get_by(WorkspaceUser, id: uuid, workspace_id: workspace_id) do
      {:ok, user}
    else
      _ -> {:error, :not_found}
    end
  end

  defp can_manage_member_auth?(%WorkspaceUser{id: id}, %WorkspaceUser{id: id}), do: true

  defp can_manage_member_auth?(%WorkspaceUser{account_type: actor_type}, %WorkspaceUser{
         account_type: "owner"
       }),
       do: actor_type == "owner"

  defp can_manage_member_auth?(_actor, _target), do: true

  defp authorize_member_auth_target(actor, target) do
    if can_manage_member_auth?(actor, target), do: :ok, else: {:error, :forbidden}
  end

  defp serialize_connection(connection, linked_user_count \\ 0, group_mappings \\ []) do
    connection
    |> OIDC.serialize()
    |> Map.put(:redirectUri, AuthUrls.oidc_callback(connection.id))
    |> Map.put(:backchannelLogoutUri, AuthUrls.oidc_backchannel_logout(connection.id))
    |> Map.put(:linkedUserCount, linked_user_count)
    |> Map.put(:groupMappings, Enum.map(group_mappings, &OIDC.serialize_group_mapping/1))
  end

  defp changeset_error(conn, changeset) do
    errors =
      Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
        Enum.reduce(opts, message, fn {key, value}, acc ->
          String.replace(acc, "%{#{key}}", to_string(value))
        end)
      end)

    conn |> put_status(:unprocessable_entity) |> json(%{status: "error", errors: errors})
  end

  defp request_error(conn, reason) do
    status =
      case reason do
        :not_found -> :not_found
        :forbidden -> :forbidden
        _ -> :unprocessable_entity
      end

    conn |> put_status(status) |> json(%{status: "error", error: error_name(reason)})
  end

  defp error_name(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_name({name, detail}) when is_atom(name), do: "#{name}: #{inspect(detail)}"
  defp error_name(reason), do: inspect(reason)
end
