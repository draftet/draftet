defmodule Backend.Accounts.SCIM do
  import Ecto.Query

  alias Backend.Accounts.{AuthIdentity, AuthUrls, ScimToken, WorkspaceSession, WorkspaceUser}
  alias Backend.Permissions.{Group, GroupMembership, RoleBinding}
  alias Backend.{CliAuth, Events, PageSync, Permissions, Realtime, Repo}
  alias Backend.Workspaces.Workspace

  @user_schema "urn:ietf:params:scim:schemas:core:2.0:User"
  @group_schema "urn:ietf:params:scim:schemas:core:2.0:Group"
  @list_schema "urn:ietf:params:scim:api:messages:2.0:ListResponse"
  @last_used_touch_interval_seconds 300

  # ---------------------------------------------------------------------------
  # Workspace SCIM bearer tokens
  # ---------------------------------------------------------------------------

  def list_tokens(workspace_id) do
    Repo.all(
      from t in ScimToken,
        where: t.workspace_id == ^workspace_id and is_nil(t.revoked_at),
        order_by: [desc: t.inserted_at]
    )
  end

  def create_token(%Workspace{} = workspace, name, created_by_id) do
    {raw, changeset} = ScimToken.build(workspace.id, name || "", created_by_id)

    case Repo.insert(changeset) do
      {:ok, token} -> {:ok, token, raw}
      {:error, changeset} -> {:error, changeset}
    end
  end

  def revoke_token(workspace_id, token_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(token_id) do
      {count, _} =
        ScimToken
        |> where(
          [t],
          t.workspace_id == ^workspace_id and t.id == ^uuid and is_nil(t.revoked_at)
        )
        |> Repo.update_all(set: [revoked_at: DateTime.utc_now()])

      if count > 0, do: :ok, else: {:error, :not_found}
    else
      :error -> {:error, :not_found}
    end
  end

  def authenticate_token(raw_token) when is_binary(raw_token) do
    hash = ScimToken.hash(raw_token)

    case Repo.one(
           from t in ScimToken,
             where: t.token_hash == ^hash and is_nil(t.revoked_at),
             preload: [:workspace]
         ) do
      %ScimToken{workspace: %Workspace{} = workspace} = token ->
        maybe_touch_token(token)
        {:ok, workspace, token}

      _ ->
        {:error, :unauthorized}
    end
  end

  def authenticate_token(_), do: {:error, :unauthorized}

  def serialize_token(%ScimToken{} = token) do
    %{
      id: token.id,
      name: token.name,
      prefix: token.token_prefix,
      createdAt: token.inserted_at,
      lastUsedAt: token.last_used_at
    }
  end

  def base_url, do: AuthUrls.scim_base()

  defp maybe_touch_token(%ScimToken{id: id, last_used_at: last_used_at}) do
    now = DateTime.utc_now()
    stale_before = DateTime.add(now, -@last_used_touch_interval_seconds, :second)

    if is_nil(last_used_at) or DateTime.compare(last_used_at, stale_before) == :lt do
      ScimToken
      |> where([t], t.id == ^id and (is_nil(t.last_used_at) or t.last_used_at < ^stale_before))
      |> Repo.update_all(set: [last_used_at: now])
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # SCIM Users
  # ---------------------------------------------------------------------------

  def list_users(%Workspace{} = workspace, params) do
    {start_index, count} = pagination(params)

    base_query =
      from u in WorkspaceUser,
        where:
          u.workspace_id == ^workspace.id and u.account_type in ["owner", "member", "guest"] and
            u.status != "removed"

    with {:ok, filtered_query} <- apply_user_filter(base_query, params["filter"]) do
      total = Repo.aggregate(filtered_query, :count)

      users =
        if count == 0 do
          []
        else
          filtered_query
          |> order_by([u], asc: u.inserted_at, asc: u.id)
          |> offset(^(start_index - 1))
          |> limit(^count)
          |> Repo.all()
        end

      {:ok, {users, total, start_index}}
    end
  end

  def get_user(%Workspace{} = workspace, user_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(user_id),
         %WorkspaceUser{} = user <-
           Repo.one(
             from u in WorkspaceUser,
               where:
                 u.workspace_id == ^workspace.id and u.id == ^uuid and
                   u.account_type in ["owner", "member", "guest"] and u.status != "removed"
           ) do
      {:ok, user}
    else
      _ -> {:error, :not_found}
    end
  end

  def create_user(%Workspace{} = workspace, params) when is_map(params) do
    with {:ok, email} <- extract_email(params),
         name <- extract_display_name(params) || email,
         external_id <- nonempty(params["externalId"]),
         active? <- extract_active(params, true) do
      now = DateTime.utc_now()
      status = if active?, do: "active", else: "suspended"

      Repo.transaction(fn ->
        if Repo.exists?(
             from u in WorkspaceUser,
               where: u.workspace_id == ^workspace.id and u.email == ^email
           ) do
          Repo.rollback(
            {:conflict, "uniqueness", "A user with that userName/email already exists"}
          )
        end

        if external_id &&
             Repo.exists?(
               from u in WorkspaceUser,
                 where: u.workspace_id == ^workspace.id and u.external_id == ^external_id
             ) do
          Repo.rollback({:conflict, "uniqueness", "A user with that externalId already exists"})
        end

        changeset =
          %WorkspaceUser{workspace_id: workspace.id}
          |> WorkspaceUser.registration_changeset(%{
            name: name,
            email: email,
            external_id: external_id,
            account_type: "member",
            source: "scim",
            status: status,
            joined_at: if(active?, do: now, else: nil),
            confirmed_at: if(active?, do: now, else: nil)
          })

        user =
          case Repo.insert(changeset) do
            {:ok, user} ->
              user

            {:error, changeset} ->
              Repo.rollback({:invalid_value, format_changeset_error(changeset)})
          end

        if active? do
          Permissions.ensure_personal_space!(workspace, user.id)
        end

        user
      end)
    end
  end

  def replace_user(%Workspace{} = workspace, user_id, params) when is_map(params) do
    with {:ok, user} <- get_user(workspace, user_id),
         {:ok, email} <- extract_email(params) do
      updates = %{
        email: email,
        name: extract_display_name(params) || user.name,
        external_id:
          if(Map.has_key?(params, "externalId"),
            do: nonempty(params["externalId"]),
            else: user.external_id
          ),
        active: extract_active(params, user.status == "active")
      }

      apply_user_updates(workspace, user, updates)
    end
  end

  def patch_user(%Workspace{} = workspace, user_id, params) when is_map(params) do
    with {:ok, user} <- get_user(workspace, user_id),
         {:ok, ops} <- extract_patch_operations(params),
         {:ok, updates} <- reduce_user_patch_ops(user, ops) do
      apply_user_updates(workspace, user, updates)
    end
  end

  def delete_user(%Workspace{} = workspace, user_id) do
    with {:ok, user} <- get_user(workspace, user_id) do
      if user.account_type == "owner" do
        {:error, {:forbidden, "Workspace owners cannot be removed via SCIM"}}
      else
        result =
          Repo.transaction(fn ->
            GroupMembership
            |> where([gm], gm.workspace_id == ^workspace.id and gm.user_id == ^user.id)
            |> Repo.delete_all()

            RoleBinding
            |> where(
              [rb],
              rb.workspace_id == ^workspace.id and rb.principal_type == "user" and
                rb.principal_id == ^user.id
            )
            |> Repo.delete_all()

            {_count, token_hashes} =
              WorkspaceSession
              |> where([s], s.workspace_user_id == ^user.id)
              |> select([s], s.token)
              |> Repo.delete_all()

            CliAuth.revoke_all_user_tokens(user.id)

            user
            |> Ecto.Changeset.change(status: "removed", external_id: nil)
            |> Repo.update!()

            PageSync.note_access_change!(workspace.id, [user.id])
            token_hashes
          end)

        case result do
          {:ok, token_hashes} ->
            Realtime.disconnect_session_token_hashes(token_hashes)
            :ok

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  defp apply_user_updates(workspace, user, updates) do
    target_active? = Map.get(updates, :active, user.status == "active")

    if user.account_type == "owner" and not target_active? do
      {:error, {:forbidden, "Workspace owners cannot be deactivated via SCIM"}}
    else
      target_status = if target_active?, do: "active", else: "suspended"
      now = DateTime.utc_now()

      result =
        Repo.transaction(fn ->
          attrs = %{
            email: Map.get(updates, :email, user.email),
            name: Map.get(updates, :name, user.name),
            external_id: Map.get(updates, :external_id, user.external_id),
            status: target_status,
            joined_at:
              if(target_active? and is_nil(user.joined_at), do: now, else: user.joined_at),
            confirmed_at:
              if(target_active? and is_nil(user.confirmed_at), do: now, else: user.confirmed_at)
          }

          updated =
            user
            |> WorkspaceUser.changeset(attrs)
            |> Repo.update()
            |> case do
              {:ok, record} ->
                record

              {:error, changeset} ->
                if unique_violation?(changeset) do
                  Repo.rollback({:conflict, "uniqueness", format_changeset_error(changeset)})
                else
                  Repo.rollback({:invalid_value, format_changeset_error(changeset)})
                end
            end

          if updated.email != user.email do
            AuthIdentity
            |> where([i], i.workspace_user_id == ^updated.id and i.type == "password")
            |> Repo.update_all(
              set: [external_subject: updated.email, updated_at: DateTime.utc_now()]
            )
          end

          token_hashes =
            if not target_active? do
              CliAuth.revoke_all_user_tokens(updated.id)

              {_count, hashes} =
                WorkspaceSession
                |> where([s], s.workspace_user_id == ^updated.id)
                |> select([s], s.token)
                |> Repo.delete_all()

              hashes
            else
              []
            end

          if target_active? and updated.account_type != "guest" do
            Permissions.ensure_personal_space!(workspace, updated.id)
          end

          if updated.status != user.status do
            PageSync.note_access_change!(workspace.id, [updated.id])
          end

          {updated, token_hashes}
        end)

      case result do
        {:ok, {updated, token_hashes}} ->
          Realtime.disconnect_session_token_hashes(token_hashes)
          {:ok, updated}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp reduce_user_patch_ops(user, ops) do
    initial = %{
      email: user.email,
      name: user.name,
      external_id: user.external_id,
      active: user.status == "active"
    }

    Enum.reduce_while(ops, {:ok, initial}, fn op, {:ok, acc} ->
      case apply_user_patch_op(acc, op) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp apply_user_patch_op(acc, %{"op" => raw_op} = op) when is_binary(raw_op) do
    action = String.downcase(raw_op)
    path = op["path"]
    value = op["value"]

    cond do
      action not in ["add", "replace", "remove"] ->
        {:error, {:invalid_syntax, "Unsupported PATCH operation #{inspect(raw_op)}"}}

      is_nil(path) or path == "" ->
        if is_map(value) and action in ["add", "replace"] do
          apply_user_map_patch(acc, value)
        else
          {:error, {:invalid_syntax, "PATCH without path requires an object value"}}
        end

      true ->
        apply_user_path_patch(acc, action, String.downcase(String.trim(path)), value)
    end
  end

  defp apply_user_patch_op(_acc, _op),
    do: {:error, {:invalid_syntax, "Each PATCH operation must specify an op"}}

  defp apply_user_map_patch(acc, value) do
    acc =
      case Map.fetch(value, "active") do
        {:ok, v} -> Map.put(acc, :active, coerce_bool(v, acc.active))
        :error -> acc
      end

    acc =
      case extract_display_name(value) do
        nil -> acc
        name -> Map.put(acc, :name, name)
      end

    acc =
      case Map.fetch(value, "externalId") do
        {:ok, v} -> Map.put(acc, :external_id, nonempty(v))
        :error -> acc
      end

    case extract_optional_email(value) do
      nil -> {:ok, acc}
      email -> {:ok, Map.put(acc, :email, email)}
    end
  end

  defp apply_user_path_patch(acc, "remove", "externalid", _value),
    do: {:ok, Map.put(acc, :external_id, nil)}

  defp apply_user_path_patch(acc, action, "active", value) when action in ["add", "replace"] do
    {:ok, Map.put(acc, :active, coerce_bool(value, acc.active))}
  end

  defp apply_user_path_patch(acc, action, path, value)
       when action in ["add", "replace"] and path in ["displayname", "name.formatted"] do
    case nonempty(value) do
      nil -> {:ok, acc}
      name -> {:ok, Map.put(acc, :name, name)}
    end
  end

  defp apply_user_path_patch(acc, action, "name", value)
       when action in ["add", "replace"] and is_map(value) do
    case extract_display_name(%{"name" => value}) do
      nil -> {:ok, acc}
      name -> {:ok, Map.put(acc, :name, name)}
    end
  end

  defp apply_user_path_patch(acc, action, path, value)
       when action in ["add", "replace"] and path in ["name.givenname", "name.familyname"] do
    case nonempty(value) do
      nil -> {:ok, acc}
      part -> {:ok, Map.put(acc, :name, part)}
    end
  end

  defp apply_user_path_patch(acc, action, "externalid", value)
       when action in ["add", "replace"] do
    {:ok, Map.put(acc, :external_id, nonempty(value))}
  end

  defp apply_user_path_patch(acc, action, "username", value) when action in ["add", "replace"] do
    case nonempty(value) do
      nil -> {:error, {:invalid_value, "userName cannot be blank"}}
      email -> {:ok, Map.put(acc, :email, String.downcase(email))}
    end
  end

  defp apply_user_path_patch(acc, action, path, value)
       when action in ["add", "replace"] do
    cond do
      path == "emails" ->
        case extract_optional_email(%{"emails" => value}) do
          nil -> {:ok, acc}
          email -> {:ok, Map.put(acc, :email, email)}
        end

      String.starts_with?(path, "emails[") and String.ends_with?(path, "].value") ->
        case nonempty(value) do
          nil -> {:ok, acc}
          email -> {:ok, Map.put(acc, :email, String.downcase(email))}
        end

      true ->
        # Ignore unknown optional SCIM attributes (e.g. title, phoneNumbers, department)
        {:ok, acc}
    end
  end

  defp apply_user_path_patch(acc, "remove", _path, _value), do: {:ok, acc}

  # ---------------------------------------------------------------------------
  # SCIM Groups
  # ---------------------------------------------------------------------------

  def list_groups(%Workspace{} = workspace, params) do
    {start_index, count} = pagination(params)

    base_query =
      from g in Group,
        where: g.workspace_id == ^workspace.id

    with {:ok, filtered_query} <- apply_group_filter(base_query, params["filter"]) do
      total = Repo.aggregate(filtered_query, :count)

      groups =
        if count == 0 do
          []
        else
          filtered_query
          |> order_by([g], asc: g.inserted_at, asc: g.id)
          |> offset(^(start_index - 1))
          |> limit(^count)
          |> preload(memberships: :user)
          |> Repo.all()
        end

      {:ok, {groups, total, start_index}}
    end
  end

  def get_group(%Workspace{} = workspace, group_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(group_id),
         %Group{} = group <-
           Repo.one(
             from g in Group,
               where: g.workspace_id == ^workspace.id and g.id == ^uuid,
               preload: [memberships: :user]
           ) do
      {:ok, group}
    else
      _ -> {:error, :not_found}
    end
  end

  def create_group(%Workspace{} = workspace, params) when is_map(params) do
    with {:ok, display_name} <- require_display_name(params),
         {:ok, member_ids} <- extract_member_ids(workspace.id, Map.get(params, "members", [])) do
      external_id = nonempty(params["externalId"])

      result =
        Events.transaction(fn ->
          group =
            %Group{workspace_id: workspace.id}
            |> Group.changeset(%{
              name: display_name,
              external_id: external_id,
              scim_managed: true
            })
            |> Repo.insert()
            |> case do
              {:ok, record} ->
                record

              {:error, changeset} ->
                if unique_violation?(changeset) do
                  Repo.rollback({:conflict, "uniqueness", format_changeset_error(changeset)})
                else
                  Repo.rollback({:invalid_value, format_changeset_error(changeset)})
                end
            end

          if member_ids != [] do
            now = DateTime.utc_now()

            entries =
              Enum.map(member_ids, fn user_id ->
                %{
                  id: Ecto.UUID.generate(),
                  workspace_id: workspace.id,
                  group_id: group.id,
                  user_id: user_id,
                  managed_by_scim: true,
                  inserted_at: now
                }
              end)

            Repo.insert_all(GroupMembership, entries,
              on_conflict: :nothing,
              conflict_target: [:workspace_id, :group_id, :user_id]
            )

            PageSync.reset_users!(workspace.id, member_ids, [])
          end

          Repo.preload(group, memberships: :user)
        end)

      result
    end
  end

  def replace_group(%Workspace{} = workspace, group_id, params) when is_map(params) do
    with {:ok, group} <- get_group(workspace, group_id),
         {:ok, display_name} <- require_display_name(params),
         {:ok, member_ids} <- extract_member_ids(workspace.id, Map.get(params, "members", [])) do
      external_id =
        if Map.has_key?(params, "externalId"),
          do: nonempty(params["externalId"]),
          else: group.external_id

      Events.transaction(fn ->
        updated =
          group
          |> Group.changeset(%{
            name: display_name,
            external_id: external_id,
            scim_managed: true
          })
          |> Repo.update()
          |> case do
            {:ok, record} ->
              record

            {:error, changeset} ->
              if unique_violation?(changeset) do
                Repo.rollback({:conflict, "uniqueness", format_changeset_error(changeset)})
              else
                Repo.rollback({:invalid_value, format_changeset_error(changeset)})
              end
          end

        reconcile_group_members!(workspace.id, updated.id, MapSet.new(member_ids))
        Repo.preload(updated, [memberships: :user], force: true)
      end)
    end
  end

  def patch_group(%Workspace{} = workspace, group_id, params) when is_map(params) do
    with {:ok, group} <- get_group(workspace, group_id),
         {:ok, ops} <- extract_patch_operations(params) do
      current_member_ids = MapSet.new(group.memberships, & &1.user_id)

      initial = %{
        name: group.name,
        external_id: group.external_id,
        member_ids: current_member_ids,
        members_touched?: false
      }

      with {:ok, state} <- reduce_group_patch_ops(workspace.id, initial, ops) do
        Events.transaction(fn ->
          updated =
            group
            |> Group.changeset(%{
              name: state.name,
              external_id: state.external_id,
              scim_managed: true
            })
            |> Repo.update()
            |> case do
              {:ok, record} ->
                record

              {:error, changeset} ->
                if unique_violation?(changeset) do
                  Repo.rollback({:conflict, "uniqueness", format_changeset_error(changeset)})
                else
                  Repo.rollback({:invalid_value, format_changeset_error(changeset)})
                end
            end

          if state.members_touched? do
            reconcile_group_members!(workspace.id, updated.id, state.member_ids)
          end

          Repo.preload(updated, [memberships: :user], force: true)
        end)
      end
    end
  end

  def delete_group(%Workspace{} = workspace, group_id) do
    with {:ok, group} <- get_group(workspace, group_id) do
      Events.transaction(fn ->
        member_ids = Enum.map(group.memberships, & &1.user_id)

        RoleBinding
        |> where(
          [rb],
          rb.workspace_id == ^workspace.id and rb.principal_type == "group" and
            rb.principal_id == ^group.id
        )
        |> Repo.delete_all()

        Repo.delete!(group)

        if member_ids != [] do
          PageSync.reset_users!(workspace.id, Enum.uniq(member_ids))
        end

        :ok
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp reconcile_group_members!(workspace_id, group_id, desired_ids) do
    existing =
      Repo.all(
        from gm in GroupMembership,
          where: gm.workspace_id == ^workspace_id and gm.group_id == ^group_id,
          select: {gm.id, gm.user_id}
      )

    existing_ids = MapSet.new(existing, &elem(&1, 1))
    removed_user_ids = MapSet.difference(existing_ids, desired_ids) |> MapSet.to_list()
    added_user_ids = MapSet.difference(desired_ids, existing_ids) |> MapSet.to_list()

    if removed_user_ids != [] do
      GroupMembership
      |> where(
        [gm],
        gm.workspace_id == ^workspace_id and gm.group_id == ^group_id and
          gm.user_id in ^removed_user_ids
      )
      |> Repo.delete_all()
    end

    if added_user_ids != [] do
      now = DateTime.utc_now()

      entries =
        Enum.map(added_user_ids, fn user_id ->
          %{
            id: Ecto.UUID.generate(),
            workspace_id: workspace_id,
            group_id: group_id,
            user_id: user_id,
            managed_by_scim: true,
            inserted_at: now
          }
        end)

      Repo.insert_all(GroupMembership, entries,
        on_conflict: :nothing,
        conflict_target: [:workspace_id, :group_id, :user_id]
      )
    end

    affected = Enum.uniq(removed_user_ids ++ added_user_ids)
    if affected != [], do: PageSync.reset_users!(workspace_id, affected, [])
    :ok
  end

  defp reduce_group_patch_ops(workspace_id, initial, ops) do
    Enum.reduce_while(ops, {:ok, initial}, fn op, {:ok, acc} ->
      case apply_group_patch_op(workspace_id, acc, op) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp apply_group_patch_op(workspace_id, acc, %{"op" => raw_op} = op) when is_binary(raw_op) do
    action = String.downcase(raw_op)
    path = op["path"]
    value = op["value"]

    cond do
      action not in ["add", "replace", "remove"] ->
        {:error, {:invalid_syntax, "Unsupported PATCH operation #{inspect(raw_op)}"}}

      is_nil(path) or path == "" ->
        apply_group_pathless_patch(workspace_id, acc, action, value)

      true ->
        apply_group_path_patch(workspace_id, acc, action, String.trim(path), value)
    end
  end

  defp apply_group_patch_op(_workspace_id, _acc, _op),
    do: {:error, {:invalid_syntax, "Each PATCH operation must specify an op"}}

  defp apply_group_pathless_patch(workspace_id, acc, action, value)
       when action in ["add", "replace"] and is_map(value) do
    acc =
      case nonempty(value["displayName"]) do
        nil -> acc
        name -> Map.put(acc, :name, name)
      end

    acc =
      if Map.has_key?(value, "externalId"),
        do: Map.put(acc, :external_id, nonempty(value["externalId"])),
        else: acc

    if Map.has_key?(value, "members") do
      with {:ok, ids} <- extract_member_ids(workspace_id, value["members"]) do
        next_ids =
          if action == "replace",
            do: MapSet.new(ids),
            else: MapSet.union(acc.member_ids, MapSet.new(ids))

        {:ok, %{acc | member_ids: next_ids, members_touched?: true}}
      end
    else
      {:ok, acc}
    end
  end

  defp apply_group_pathless_patch(_workspace_id, _acc, _action, _value),
    do: {:error, {:invalid_syntax, "PATCH without path requires an object value"}}

  defp apply_group_path_patch(workspace_id, acc, action, path, value) do
    lower = String.downcase(path)

    cond do
      lower == "displayname" and action in ["add", "replace"] ->
        case nonempty(value) do
          nil -> {:error, {:invalid_value, "displayName cannot be blank"}}
          name -> {:ok, %{acc | name: name}}
        end

      lower == "externalid" and action in ["add", "replace"] ->
        {:ok, %{acc | external_id: nonempty(value)}}

      lower == "externalid" and action == "remove" ->
        {:ok, %{acc | external_id: nil}}

      lower == "members" and action == "add" ->
        with {:ok, ids} <- extract_member_ids(workspace_id, value) do
          {:ok,
           %{
             acc
             | member_ids: MapSet.union(acc.member_ids, MapSet.new(ids)),
               members_touched?: true
           }}
        end

      lower == "members" and action == "replace" ->
        with {:ok, ids} <- extract_member_ids(workspace_id, value || []) do
          {:ok, %{acc | member_ids: MapSet.new(ids), members_touched?: true}}
        end

      lower == "members" and action == "remove" ->
        if is_nil(value) do
          {:ok, %{acc | member_ids: MapSet.new(), members_touched?: true}}
        else
          ids = extract_raw_member_values(value)

          {:ok,
           %{
             acc
             | member_ids: MapSet.difference(acc.member_ids, MapSet.new(ids)),
               members_touched?: true
           }}
        end

      action == "remove" and String.starts_with?(lower, "members[") ->
        case Regex.run(~r/^members\[\s*value\s+eq\s+"([^"]+)"\s*\]$/i, path) do
          [_, target_id] ->
            {:ok,
             %{acc | member_ids: MapSet.delete(acc.member_ids, target_id), members_touched?: true}}

          _ ->
            {:error, {:invalid_path, "Unsupported member filter path #{path}"}}
        end

      true ->
        {:ok, acc}
    end
  end

  defp extract_member_ids(workspace_id, members) do
    raw_ids = extract_raw_member_values(members)

    if raw_ids == [] do
      {:ok, []}
    else
      valid_uuids =
        Enum.reduce_while(raw_ids, {:ok, []}, fn raw, {:ok, acc} ->
          case Ecto.UUID.cast(raw) do
            {:ok, uuid} -> {:cont, {:ok, [uuid | acc]}}
            :error -> {:halt, {:error, {:invalid_value, "Invalid member id #{inspect(raw)}"}}}
          end
        end)

      with {:ok, uuids} <- valid_uuids do
        unique_ids = Enum.uniq(uuids)

        existing_ids =
          Repo.all(
            from u in WorkspaceUser,
              where: u.workspace_id == ^workspace_id and u.id in ^unique_ids,
              select: u.id
          )

        if length(existing_ids) == length(unique_ids) do
          {:ok, existing_ids}
        else
          {:error, {:invalid_value, "One or more member ids do not belong to this workspace"}}
        end
      end
    end
  end

  defp extract_raw_member_values(members) when is_list(members) do
    members
    |> Enum.map(fn
      %{"value" => v} when is_binary(v) -> String.trim(v)
      v when is_binary(v) -> String.trim(v)
      _ -> nil
    end)
    |> Enum.reject(&(&1 in [nil, ""]))
  end

  defp extract_raw_member_values(%{"value" => v}) when is_binary(v), do: [String.trim(v)]
  defp extract_raw_member_values(_), do: []

  # ---------------------------------------------------------------------------
  # SCIM Serialization & Discovery
  # ---------------------------------------------------------------------------

  def serialize_user(%WorkspaceUser{} = user, base \\ base_url()) do
    %{
      "schemas" => [@user_schema],
      "id" => user.id,
      "externalId" => user.external_id,
      "userName" => user.email,
      "displayName" => user.name,
      "name" => %{
        "formatted" => user.name
      },
      "emails" => [
        %{
          "value" => user.email,
          "type" => "work",
          "primary" => true
        }
      ],
      "active" => user.status == "active",
      "meta" => %{
        "resourceType" => "User",
        "created" => iso8601(user.inserted_at),
        "lastModified" => iso8601(user.updated_at),
        "location" => "#{base}/Users/#{user.id}"
      }
    }
    |> drop_nil_external_id()
  end

  def serialize_group(%Group{} = group, base \\ base_url()) do
    members =
      if Ecto.assoc_loaded?(group.memberships) do
        group.memberships
        |> Enum.filter(&(&1.user && &1.user.status != "removed"))
        |> Enum.map(fn membership ->
          %{
            "value" => membership.user.id,
            "display" => membership.user.name || membership.user.email,
            "$ref" => "#{base}/Users/#{membership.user.id}"
          }
        end)
      else
        []
      end

    %{
      "schemas" => [@group_schema],
      "id" => group.id,
      "externalId" => group.external_id,
      "displayName" => group.name,
      "members" => members,
      "meta" => %{
        "resourceType" => "Group",
        "created" => iso8601(group.inserted_at),
        "lastModified" => iso8601(group.updated_at),
        "location" => "#{base}/Groups/#{group.id}"
      }
    }
    |> drop_nil_external_id()
  end

  def serialize_list_response(resources, total_results, start_index) do
    %{
      "schemas" => [@list_schema],
      "totalResults" => total_results,
      "startIndex" => start_index,
      "itemsPerPage" => length(resources),
      "Resources" => resources
    }
  end

  def service_provider_config(base \\ base_url()) do
    %{
      "schemas" => ["urn:ietf:params:scim:schemas:core:2.0:ServiceProviderConfig"],
      "patch" => %{"supported" => true},
      "bulk" => %{"supported" => false, "maxOperations" => 0, "maxPayloadSize" => 0},
      "filter" => %{"supported" => true, "maxResults" => 200},
      "changePassword" => %{"supported" => false},
      "sort" => %{"supported" => false},
      "etag" => %{"supported" => false},
      "authenticationSchemes" => [
        %{
          "type" => "oauthbearertoken",
          "name" => "OAuth Bearer Token",
          "description" => "Authentication scheme using the OAuth Bearer Token Standard",
          "primary" => true
        }
      ],
      "meta" => %{
        "resourceType" => "ServiceProviderConfig",
        "location" => "#{base}/ServiceProviderConfig"
      }
    }
  end

  def resource_types(base \\ base_url()) do
    resources = [
      %{
        "schemas" => ["urn:ietf:params:scim:schemas:core:2.0:ResourceType"],
        "id" => "User",
        "name" => "User",
        "endpoint" => "/Users",
        "schema" => @user_schema,
        "meta" => %{
          "resourceType" => "ResourceType",
          "location" => "#{base}/ResourceTypes/User"
        }
      },
      %{
        "schemas" => ["urn:ietf:params:scim:schemas:core:2.0:ResourceType"],
        "id" => "Group",
        "name" => "Group",
        "endpoint" => "/Groups",
        "schema" => @group_schema,
        "meta" => %{
          "resourceType" => "ResourceType",
          "location" => "#{base}/ResourceTypes/Group"
        }
      }
    ]

    serialize_list_response(resources, length(resources), 1)
  end

  def schemas(base \\ base_url()) do
    resources = [
      %{
        "id" => @user_schema,
        "name" => "User",
        "description" => "Workspace User Account",
        "meta" => %{"resourceType" => "Schema", "location" => "#{base}/Schemas/#{@user_schema}"}
      },
      %{
        "id" => @group_schema,
        "name" => "Group",
        "description" => "Workspace Permission Group",
        "meta" => %{"resourceType" => "Schema", "location" => "#{base}/Schemas/#{@group_schema}"}
      }
    ]

    serialize_list_response(resources, length(resources), 1)
  end

  # ---------------------------------------------------------------------------
  # Filter & Parsing Helpers
  # ---------------------------------------------------------------------------

  defp apply_user_filter(query, nil), do: {:ok, query}
  defp apply_user_filter(query, ""), do: {:ok, query}

  defp apply_user_filter(query, filter) when is_binary(filter) do
    case parse_eq_filter(filter) do
      {:ok, attr, value} ->
        case String.downcase(attr) do
          a when a in ["username", "emails.value", "emails[type eq \"work\"].value"] ->
            down = String.downcase(value)
            {:ok, where(query, [u], u.email == ^down)}

          "externalid" ->
            {:ok, where(query, [u], u.external_id == ^value)}

          "id" ->
            case Ecto.UUID.cast(value) do
              {:ok, uuid} -> {:ok, where(query, [u], u.id == ^uuid)}
              :error -> {:ok, where(query, [u], false)}
            end

          _ ->
            {:error, {:invalid_filter, "Unsupported user filter attribute #{attr}"}}
        end

      :error ->
        {:error, {:invalid_filter, "Unsupported filter expression"}}
    end
  end

  defp apply_group_filter(query, nil), do: {:ok, query}
  defp apply_group_filter(query, ""), do: {:ok, query}

  defp apply_group_filter(query, filter) when is_binary(filter) do
    case parse_eq_filter(filter) do
      {:ok, attr, value} ->
        case String.downcase(attr) do
          "displayname" ->
            {:ok, where(query, [g], fragment("lower(?) = lower(?)", g.name, ^value))}

          "externalid" ->
            {:ok, where(query, [g], g.external_id == ^value)}

          "id" ->
            case Ecto.UUID.cast(value) do
              {:ok, uuid} -> {:ok, where(query, [g], g.id == ^uuid)}
              :error -> {:ok, where(query, [g], false)}
            end

          _ ->
            {:error, {:invalid_filter, "Unsupported group filter attribute #{attr}"}}
        end

      :error ->
        {:error, {:invalid_filter, "Unsupported filter expression"}}
    end
  end

  defp parse_eq_filter(filter) do
    trimmed = String.trim(filter)

    case Regex.run(~r/^([a-zA-Z0-9_.\[\] ="']+)\s+eq\s+"((?:\\.|[^"\\])*)"$/i, trimmed) do
      [_, attr, escaped_val] ->
        val = String.replace(escaped_val, "\\\"", "\"")
        {:ok, String.trim(attr), val}

      _ ->
        :error
    end
  end

  defp pagination(params) do
    start_index =
      case parse_int(params["startIndex"]) do
        n when is_integer(n) and n >= 1 -> n
        _ -> 1
      end

    count =
      case parse_int(params["count"]) do
        n when is_integer(n) and n >= 0 -> min(n, 200)
        _ -> 100
      end

    {start_index, count}
  end

  defp parse_int(val) when is_integer(val), do: val

  defp parse_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_int(_), do: nil

  defp extract_email(params) do
    case extract_optional_email(params) do
      nil -> {:error, {:invalid_value, "userName or emails is required"}}
      email -> {:ok, email}
    end
  end

  defp extract_optional_email(params) do
    email =
      from_emails_list(params["emails"]) ||
        nonempty(params["userName"])

    case email do
      nil -> nil
      val -> String.downcase(val)
    end
  end

  defp from_emails_list(emails) when is_list(emails) do
    primary =
      Enum.find(emails, fn
        %{"primary" => true, "value" => v} when is_binary(v) -> String.trim(v) != ""
        _ -> false
      end)

    chosen =
      primary ||
        Enum.find(emails, fn
          %{"value" => v} when is_binary(v) -> String.trim(v) != ""
          _ -> false
        end)

    case chosen do
      %{"value" => v} -> nonempty(v)
      _ -> nil
    end
  end

  defp from_emails_list(_), do: nil

  defp extract_display_name(params) do
    nonempty(params["displayName"]) ||
      case params["name"] do
        %{} = name_map ->
          nonempty(name_map["formatted"]) ||
            (
              parts =
                [nonempty(name_map["givenName"]), nonempty(name_map["familyName"])]
                |> Enum.reject(&is_nil/1)

              if parts == [], do: nil, else: Enum.join(parts, " ")
            )

        _ ->
          nil
      end
  end

  defp require_display_name(params) do
    case nonempty(params["displayName"]) do
      nil -> {:error, {:invalid_value, "displayName is required"}}
      name -> {:ok, name}
    end
  end

  defp extract_active(params, default) do
    case Map.fetch(params, "active") do
      {:ok, value} -> coerce_bool(value, default)
      :error -> default
    end
  end

  defp coerce_bool(val, _default) when is_boolean(val), do: val
  defp coerce_bool("true", _default), do: true
  defp coerce_bool("True", _default), do: true
  defp coerce_bool("false", _default), do: false
  defp coerce_bool("False", _default), do: false
  defp coerce_bool(_, default), do: default

  defp extract_patch_operations(%{"Operations" => ops}) when is_list(ops), do: {:ok, ops}
  defp extract_patch_operations(%{"operations" => ops}) when is_list(ops), do: {:ok, ops}

  defp extract_patch_operations(_),
    do: {:error, {:invalid_syntax, "Operations array is required"}}

  defp nonempty(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp nonempty(_), do: nil

  defp drop_nil_external_id(%{"externalId" => nil} = map), do: Map.delete(map, "externalId")
  defp drop_nil_external_id(map), do: map

  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso8601(_), do: nil

  defp unique_violation?(changeset) do
    Enum.any?(changeset.errors, fn {_field, {_msg, opts}} ->
      Keyword.get(opts, :constraint) == :unique
    end)
  end

  defp format_changeset_error(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {k, v}, acc ->
        String.replace(acc, "%{#{k}}", to_string(v))
      end)
    end)
    |> Enum.map_join("; ", fn {field, msgs} -> "#{field} #{Enum.join(msgs, ", ")}" end)
  end
end
