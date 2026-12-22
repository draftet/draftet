defmodule Backend.Accounts.AuthenticationPolicy do
  import Ecto.Query

  alias Backend.Accounts.{
    AuthIdentity,
    OidcConnection,
    WorkspaceSession,
    WorkspaceUser
  }

  alias Backend.Repo
  alias Backend.Realtime
  alias Backend.Workspaces.Workspace

  @policies ~w(password_or_sso sso_required)

  def policies, do: @policies

  def update(%Workspace{} = workspace, policy) when policy in @policies do
    result =
      Repo.transaction(fn ->
        workspace = lock_workspace!(workspace.id)

        if policy == "sso_required" and not active_sso_connection?(workspace.id) do
          Repo.rollback(:active_sso_connection_required)
        end

        updated =
          workspace
          |> Workspace.authentication_policy_changeset(%{authentication_policy: policy})
          |> Repo.update!()

        revoked_token_hashes =
          if policy == "sso_required",
            do: revoke_non_owner_password_sessions(workspace.id),
            else: []

        {updated, revoked_token_hashes}
      end)

    case result do
      {:ok, {updated, token_hashes}} ->
        Realtime.disconnect_session_token_hashes(token_hashes)
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def update(%Workspace{}, _policy), do: {:error, :invalid_authentication_policy}

  def password_login_allowed?(
        %Workspace{authentication_policy: "sso_required"},
        %WorkspaceUser{} = user
      ),
      do: user.account_type == "owner"

  def password_login_allowed?(%Workspace{}, %WorkspaceUser{}), do: true

  def ensure_connection_can_be_disabled(%OidcConnection{} = connection) do
    workspace = lock_workspace!(connection.workspace_id)

    if workspace.authentication_policy == "sso_required" and connection.status == "active" and
         not other_active_sso_connection?(connection) do
      {:error, :last_required_sso_connection}
    else
      :ok
    end
  end

  def sso_rollout_summary(workspace_id) do
    active_connection_ids =
      Repo.all(
        from connection in OidcConnection,
          where:
            connection.workspace_id == ^workspace_id and connection.status == "active" and
              not is_nil(connection.last_tested_at) and is_nil(connection.last_test_error),
          select: connection.id
      )

    non_owner_members =
      Repo.all(
        from user in WorkspaceUser,
          where:
            user.workspace_id == ^workspace_id and user.status == "active" and
              user.account_type in ["member", "guest"],
          order_by: [asc: fragment("lower(coalesce(?, ?))", user.name, user.email)]
      )

    linked_user_ids =
      if active_connection_ids == [] do
        MapSet.new()
      else
        Repo.all(
          from identity in AuthIdentity,
            where:
              identity.workspace_id == ^workspace_id and identity.type == "oidc" and
                identity.connection_id in ^active_connection_ids,
            distinct: identity.workspace_user_id,
            select: identity.workspace_user_id
        )
        |> MapSet.new()
      end

    {linked_members, unlinked_members} =
      Enum.split_with(non_owner_members, &MapSet.member?(linked_user_ids, &1.id))

    now = DateTime.utc_now()

    active_password_sessions =
      Repo.aggregate(
        from(session in WorkspaceSession,
          join: user in WorkspaceUser,
          on: user.id == session.workspace_user_id,
          join: identity in AuthIdentity,
          on: identity.id == session.auth_identity_id,
          where:
            user.workspace_id == ^workspace_id and user.status == "active" and
              user.account_type in ["member", "guest"] and
              identity.type == "password" and
              session.expires_at > ^now
        ),
        :count
      )

    owner_count =
      Repo.aggregate(
        from(user in WorkspaceUser,
          where:
            user.workspace_id == ^workspace_id and user.status == "active" and
              user.account_type == "owner"
        ),
        :count
      )

    %{
      activeConnectionCount: length(active_connection_ids),
      totalActiveMembers: length(non_owner_members),
      linkedSsoMembers: length(linked_members),
      unlinkedMemberCount: length(unlinked_members),
      unlinkedMembers:
        unlinked_members
        |> Enum.take(50)
        |> Enum.map(fn user ->
          %{
            id: user.id,
            name: user.name,
            email: user.email,
            accountType: user.account_type
          }
        end),
      activePasswordSessions: active_password_sessions,
      ownerCount: owner_count
    }
  end

  defp active_sso_connection?(workspace_id) do
    Repo.exists?(
      from connection in OidcConnection,
        where:
          connection.workspace_id == ^workspace_id and connection.status == "active" and
            not is_nil(connection.last_tested_at) and is_nil(connection.last_test_error)
    )
  end

  defp lock_workspace!(workspace_id) do
    Repo.one!(
      from workspace in Workspace, where: workspace.id == ^workspace_id, lock: "FOR UPDATE"
    )
  end

  defp other_active_sso_connection?(connection) do
    Repo.exists?(
      from candidate in OidcConnection,
        where:
          candidate.workspace_id == ^connection.workspace_id and candidate.status == "active" and
            candidate.id != ^connection.id and not is_nil(candidate.last_tested_at) and
            is_nil(candidate.last_test_error)
    )
  end

  defp revoke_non_owner_password_sessions(workspace_id) do
    password_identity_ids =
      from identity in AuthIdentity,
        where: identity.workspace_id == ^workspace_id and identity.type == "password",
        select: identity.id

    sessions =
      WorkspaceSession
      |> join(:inner, [session], user in WorkspaceUser, on: user.id == session.workspace_user_id)
      |> where(
        [session, user],
        user.workspace_id == ^workspace_id and user.account_type != "owner" and
          session.auth_identity_id in subquery(password_identity_ids)
      )

    token_hashes = Repo.all(select(sessions, [session, _user], session.token))
    Repo.delete_all(sessions)

    token_hashes
  end
end
