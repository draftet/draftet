defmodule Backend.Accounts.FederatedLogin do
  import Ecto.Query
  require Logger

  alias Backend.Accounts.{
    AuthIdentity,
    LoginCode,
    OidcConnection,
    OidcGroupMapping,
    WorkspaceUser
  }

  alias Backend.Permissions.GroupMembership
  alias Backend.{Events, PageSync, Permissions, Repo}

  def finish(%OidcConnection{} = connection, external_subject, profile, opts \\ [])
      when is_binary(external_subject) and is_map(profile) do
    result =
      case existing_identity(connection, external_subject) do
        {identity, workspace_user} ->
          {:ok, :existing, identity, workspace_user}

        nil ->
          case resolve_new_identity(connection, external_subject, profile) do
            {:ok, identity, workspace_user} -> {:ok, :new, identity, workspace_user}
            {:error, reason} -> {:error, reason}
          end
      end

    with {:ok, kind, identity, workspace_user} <- result do
      if workspace_user.status == "active" do
        workspace_user =
          if kind == :existing and connection.sync_profile_on_login != false do
            sync_profile(workspace_user, profile)
          else
            workspace_user
          end

        reconcile_group_memberships(
          connection,
          workspace_user,
          Map.get(profile, :groups, :missing)
        )

        issue_login_code(identity, workspace_user, opts)
      else
        {:error, :inactive_user}
      end
    end
  end

  defp sync_profile(%WorkspaceUser{} = workspace_user, profile) do
    desired_name = nonempty(profile[:name])
    desired_avatar = nonempty(profile[:avatar])

    desired_email =
      case nonempty(profile[:email]) do
        nil -> nil
        email -> String.downcase(email)
      end

    base_attrs =
      %{}
      |> maybe_put_changed(:name, desired_name, workspace_user.name)
      |> maybe_put_changed(:avatar, desired_avatar, workspace_user.avatar)

    email_changing? = is_binary(desired_email) and desired_email != workspace_user.email

    if base_attrs == %{} and not email_changing? do
      workspace_user
    else
      case Repo.transaction(fn ->
             locked =
               Repo.one!(
                 from u in WorkspaceUser,
                   where: u.id == ^workspace_user.id,
                   lock: "FOR UPDATE"
               )

             email_allowed? =
               if email_changing? do
                 collision? =
                   Repo.exists?(
                     from u in WorkspaceUser,
                       where:
                         u.workspace_id == ^locked.workspace_id and u.email == ^desired_email and
                           u.id != ^locked.id
                   )

                 if collision? do
                   Logger.warning(
                     "Skipped OIDC email sync for workspace_user=#{locked.id} because target email is already in use in workspace=#{locked.workspace_id}"
                   )

                   false
                 else
                   true
                 end
               else
                 false
               end

             attrs =
               if email_allowed?,
                 do: Map.put(base_attrs, :email, desired_email),
                 else: base_attrs

             if attrs == %{} do
               locked
             else
               case locked |> WorkspaceUser.changeset(attrs) |> Repo.update() do
                 {:ok, updated} ->
                   if email_allowed? do
                     sync_password_identity_email!(locked.id, desired_email)
                   end

                   updated

                 {:error, _changeset} ->
                   # If a concurrent email collision occurred, fall back to non-email profile fields
                   if base_attrs != %{} do
                     case locked |> WorkspaceUser.changeset(base_attrs) |> Repo.update() do
                       {:ok, updated} -> updated
                       {:error, _} -> locked
                     end
                   else
                     locked
                   end
               end
             end
           end) do
        {:ok, updated} -> Repo.preload(updated, :workspace)
        {:error, _} -> workspace_user
      end
    end
  end

  defp sync_password_identity_email!(workspace_user_id, new_email) do
    AuthIdentity
    |> where([i], i.workspace_user_id == ^workspace_user_id and i.type == "password")
    |> Repo.update_all(set: [external_subject: new_email, updated_at: DateTime.utc_now()])

    :ok
  end

  defp maybe_put_changed(attrs, _key, nil, _current), do: attrs
  defp maybe_put_changed(attrs, _key, value, value), do: attrs
  defp maybe_put_changed(attrs, key, value, _current), do: Map.put(attrs, key, value)

  def consume_login_code(code) when is_binary(code) do
    case consume_login_code_with_meta(code) do
      {:ok, {workspace_user, identity, _meta}} -> {:ok, {workspace_user, identity}}
      {:error, reason} -> {:error, reason}
    end
  end

  def consume_login_code_with_meta(code) when is_binary(code) do
    Repo.transaction(fn ->
      with {:ok, query} <- LoginCode.consume_query(code),
           %LoginCode{} = login_code <- Repo.one(query) do
        workspace_user =
          WorkspaceUser
          |> Repo.get!(login_code.workspace_user_id)
          |> Repo.preload(:workspace)

        if workspace_user.status != "active", do: Repo.rollback(:inactive_user)
        Repo.delete!(login_code)

        {workspace_user, Repo.get!(AuthIdentity, login_code.auth_identity_id),
         %{
           encrypted_id_token: login_code.encrypted_id_token,
           oidc_sid: login_code.oidc_sid
         }}
      else
        _ -> Repo.rollback(:invalid_login_code)
      end
    end)
  end

  defp existing_identity(connection, external_subject) do
    case Repo.get_by(AuthIdentity,
           workspace_id: connection.workspace_id,
           type: "oidc",
           connection_id: connection.id,
           external_subject: external_subject
         ) do
      %AuthIdentity{} = identity ->
        {identity,
         Repo.get!(WorkspaceUser, identity.workspace_user_id) |> Repo.preload(:workspace)}

      nil ->
        nil
    end
  end

  defp resolve_new_identity(connection, external_subject, profile) do
    with {:ok, email} <- required_email(profile) do
      link_identity(connection, external_subject, profile, email)
    end
  end

  defp issue_login_code(identity, workspace_user, opts) do
    {code, login_code} = LoginCode.build(workspace_user, identity, opts)
    Repo.insert!(login_code)
    {:ok, code, workspace_user.workspace.slug}
  end

  defp reconcile_group_memberships(_connection, _workspace_user, :missing), do: :ok

  defp reconcile_group_memberships(
         %OidcConnection{} = connection,
         %WorkspaceUser{} = user,
         groups
       )
       when is_list(groups) do
    mappings =
      Repo.all(
        from m in OidcGroupMapping,
          where: m.connection_id == ^connection.id,
          select: {m.external_group, m.group_id}
      )

    if mappings == [] do
      :ok
    else
      group_set = MapSet.new(groups)

      desired_group_ids =
        mappings
        |> Enum.filter(fn {ext, _gid} -> MapSet.member?(group_set, ext) end)
        |> Enum.map(&elem(&1, 1))
        |> MapSet.new()

      {:ok, :ok} =
        Events.transaction(fn ->
          existing_memberships =
            Repo.all(
              from gm in GroupMembership,
                where: gm.workspace_id == ^connection.workspace_id and gm.user_id == ^user.id,
                select: {gm.id, gm.group_id, gm.managed_by_connection_id}
            )

          existing_group_ids = MapSet.new(existing_memberships, &elem(&1, 1))

          to_remove_ids =
            existing_memberships
            |> Enum.filter(fn {_id, gid, managed_conn_id} ->
              managed_conn_id == connection.id and not MapSet.member?(desired_group_ids, gid)
            end)
            |> Enum.map(&elem(&1, 0))

          removed_count =
            if to_remove_ids == [] do
              0
            else
              {count, _} =
                GroupMembership
                |> where([gm], gm.id in ^to_remove_ids)
                |> Repo.delete_all()

              count
            end

          to_add_group_ids =
            desired_group_ids
            |> MapSet.difference(existing_group_ids)
            |> MapSet.to_list()

          now = DateTime.utc_now()

          added_count =
            if to_add_group_ids == [] do
              0
            else
              entries =
                Enum.map(to_add_group_ids, fn group_id ->
                  %{
                    id: Ecto.UUID.generate(),
                    workspace_id: connection.workspace_id,
                    group_id: group_id,
                    user_id: user.id,
                    managed_by_connection_id: connection.id,
                    managed_by_scim: false,
                    inserted_at: now
                  }
                end)

              {count, _} =
                Repo.insert_all(GroupMembership, entries,
                  on_conflict: :nothing,
                  conflict_target: [:workspace_id, :group_id, :user_id]
                )

              count
            end

          if removed_count > 0 or added_count > 0 do
            PageSync.reset_users!(connection.workspace_id, [user.id], [])
          end

          :ok
        end)

      :ok
    end
  end

  defp reconcile_group_memberships(_connection, _user, _other), do: :ok

  defp link_identity(connection, external_subject, profile, email) do
    Repo.transaction(fn ->
      existing_user =
        Repo.get_by(WorkspaceUser, workspace_id: connection.workspace_id, email: email)

      workspace_user =
        case existing_user do
          %WorkspaceUser{status: status} when status in ["suspended", "removed"] ->
            Repo.rollback(:inactive_user)

          %WorkspaceUser{status: "invited"} = user ->
            user
            |> WorkspaceUser.changeset(%{
              status: "active",
              source: "sso",
              joined_at: DateTime.utc_now(),
              confirmed_at: DateTime.utc_now()
            })
            |> update_or_rollback()

          %WorkspaceUser{} = user ->
            user

          nil when connection.jit_provisioning ->
            create_jit_user(connection, profile, email)

          nil ->
            Repo.rollback(:not_provisioned)
        end

      identity =
        %AuthIdentity{
          workspace_id: connection.workspace_id,
          workspace_user_id: workspace_user.id
        }
        |> AuthIdentity.changeset(%{
          type: "oidc",
          connection_id: connection.id,
          external_subject: external_subject
        })
        |> insert_or_rollback()

      {identity, Repo.preload(workspace_user, :workspace)}
    end)
    |> case do
      {:ok, {identity, workspace_user}} -> {:ok, identity, workspace_user}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_jit_user(connection, profile, email) do
    workspace_user =
      %WorkspaceUser{workspace_id: connection.workspace_id}
      |> WorkspaceUser.registration_changeset(%{
        name: nonempty(profile[:name]) || email,
        email: email,
        avatar: nonempty(profile[:avatar]),
        account_type: "member",
        source: "sso",
        status: "active",
        joined_at: DateTime.utc_now(),
        confirmed_at: DateTime.utc_now()
      })
      |> insert_or_rollback()

    workspace = Backend.Workspaces.get_workspace!(connection.workspace_id)
    Permissions.ensure_personal_space!(workspace, workspace_user.id)
    workspace_user
  end

  defp required_email(profile) do
    case nonempty(profile[:email]) do
      nil -> {:error, {:missing_claim, "email"}}
      email -> {:ok, String.downcase(email)}
    end
  end

  defp nonempty(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp nonempty(_value), do: nil

  defp insert_or_rollback(changeset) do
    case Repo.insert(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp update_or_rollback(changeset) do
    case Repo.update(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end
end
