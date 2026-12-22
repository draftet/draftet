defmodule BackendWeb.PermissionController do
  use BackendWeb, :controller

  import Ecto.Query

  alias Backend.{Accounts, Authz, People, Permissions, Repo, Workspaces}
  alias Backend.Agents.Agent
  alias Backend.Apps.App
  alias Backend.Blocks.Block
  alias Backend.Permissions.Capabilities

  def index(conn, %{"workspace_id" => workspace_id}) do
    workspace = Workspaces.get_workspace!(workspace_id)
    authorize!(conn.assigns.current_user, :manage_workspace, workspace)
    personal_counts = Permissions.personal_content_counts(workspace.id)

    json(conn, %{
      workspaceId: workspace.id,
      capabilities: Enum.map(Capabilities.all(), &Atom.to_string/1),
      spaces: Enum.map(Permissions.list_spaces(workspace.id), &Permissions.serialize_space/1),
      roles: Enum.map(Permissions.list_roles(workspace.id), &Permissions.serialize_role/1),
      groups: Enum.map(Permissions.list_groups(workspace.id), &Permissions.serialize_group/1),
      bindings:
        Enum.map(Permissions.list_bindings(workspace.id), &Permissions.serialize_binding/1),
      members:
        Enum.map(
          Permissions.list_members(workspace.id),
          &Permissions.serialize_membership_with_content(
            &1,
            Map.get(personal_counts, &1.id, 0)
          )
        )
    })
  rescue
    error -> render_exception(conn, error)
  end

  def settings(conn, %{"workspace_id" => workspace_id}) do
    workspace = Workspaces.get_workspace!(workspace_id)
    actor = conn.assigns.current_user

    {can_manage_roles, can_create_spaces, can_manage_groups, can_invite_members,
     can_manage_members, can_browse_directory?, shared_spaces, roles, manageable_space_ids,
     space_permissions} =
      Authz.with_cache(fn ->
        roles? = Authz.can?(actor, :manage_roles, workspace)
        create_spaces? = Authz.can?(actor, :manage_space, workspace)
        groups? = Authz.can?(actor, :manage_groups, workspace)
        invite? = Authz.can?(actor, :invite_members, workspace)
        members? = Authz.can?(actor, :manage_workspace, workspace)
        browse? = Authz.can?(actor, :browse_member_directory, workspace)
        spaces = Permissions.list_shared_spaces(workspace.id)
        all_roles = Permissions.list_roles(workspace.id)
        owner? = Workspaces.owner?(actor.id, workspace.id)

        perms_by_space =
          Map.new(spaces, fn space ->
            can_space? = Authz.can?(actor, :manage_space, space)
            can_space_roles? = Authz.can?(actor, :manage_space_roles, space)

            delegable_role_ids =
              if can_space_roles?,
                do:
                  Permissions.delegable_roles_for_scope(actor, space, all_roles, owner?)
                  |> Enum.map(& &1.id),
                else: []

            {space.id,
             %{
               canManageSpace: can_space?,
               canManageRoles: can_space_roles?,
               delegableRoleIds: delegable_role_ids
             }}
          end)

        manageable_ids =
          spaces
          |> Enum.filter(fn space ->
            perms = Map.fetch!(perms_by_space, space.id)
            create_spaces? or perms.canManageSpace or perms.canManageRoles
          end)
          |> Enum.map(& &1.id)

        {roles?, create_spaces?, groups?, invite?, members?, browse?, spaces, all_roles,
         manageable_ids, perms_by_space}
      end)

    can_manage_spaces = can_create_spaces or manageable_space_ids != []

    has_workspace_admin? =
      can_manage_roles or can_create_spaces or can_manage_groups or can_invite_members or
        can_manage_members

    unless has_workspace_admin? or manageable_space_ids != [],
      do: raise(BackendWeb.ForbiddenError)

    auth_methods_by_user =
      if can_manage_members,
        do: Accounts.list_workspace_member_auth_methods(workspace.id),
        else: %{}

    personal_counts =
      if can_manage_members,
        do: Permissions.personal_content_counts(workspace.id),
        else: %{}

    {agent_meta, app_meta} = load_agent_and_app_meta(actor, workspace.id)

    can_see_directory? = has_workspace_admin? or can_browse_directory?

    members =
      if can_see_directory? do
        Permissions.list_members(workspace.id)
        |> Enum.flat_map(fn membership ->
          base =
            cond do
              can_manage_members ->
                membership
                |> Permissions.serialize_membership_with_content(
                  Map.get(personal_counts, membership.id, 0)
                )
                |> Map.put(:authMethods, Map.get(auth_methods_by_user, membership.id, []))

              has_workspace_admin? ->
                Permissions.serialize_membership(membership)

              membership.status == "active" ->
                # Space-only admins get assignable active members without emails or inactive accounts.
                %{
                  id: membership.id,
                  userId: membership.id,
                  name: membership.name,
                  email: nil,
                  accountType: membership.account_type,
                  status: membership.status
                }

              true ->
                nil
            end

          if is_nil(base) do
            []
          else
            case membership.account_type do
              "agent" ->
                case Map.get(agent_meta, membership.id) do
                  nil -> []
                  meta -> [Map.merge(base, meta)]
                end

              "app" ->
                case Map.get(app_meta, membership.id) do
                  nil -> []
                  meta -> [Map.merge(base, meta)]
                end

              _ ->
                [base]
            end
          end
        end)
      else
        []
      end

    visible_spaces =
      if has_workspace_admin? do
        shared_spaces
      else
        manageable_set = MapSet.new(manageable_space_ids)
        Enum.filter(shared_spaces, &MapSet.member?(manageable_set, &1.id))
      end

    bindings =
      if has_workspace_admin? do
        Permissions.list_bindings(workspace.id, ["space", "workspace"])
      else
        Permissions.list_space_bindings(workspace.id, manageable_space_ids)
      end

    groups =
      if has_workspace_admin? do
        Enum.map(Permissions.list_groups(workspace.id), &Permissions.serialize_group/1)
      else
        bound_group_ids =
          bindings
          |> Enum.filter(&(&1.principal_type == "group"))
          |> MapSet.new(& &1.principal_id)

        Permissions.list_group_summaries(workspace.id)
        |> Enum.filter(fn group ->
          can_see_directory? or MapSet.member?(bound_group_ids, group.id)
        end)
        |> Enum.map(&Map.put(&1, :memberIds, []))
      end

    visible_space_ids = MapSet.new(visible_spaces, & &1.id)

    visible_space_permissions =
      Map.filter(space_permissions, fn {id, _} -> MapSet.member?(visible_space_ids, id) end)

    json(conn, %{
      workspaceId: workspace.id,
      capabilities: Enum.map(Capabilities.all(), &Atom.to_string/1),
      canManageRoles: can_manage_roles,
      canManageSpaces: can_manage_spaces,
      canCreateSpaces: can_create_spaces,
      manageableSpaceIds: manageable_space_ids,
      spacePermissions: visible_space_permissions,
      canManageGroups: can_manage_groups,
      canInviteMembers: can_invite_members,
      canManageMembers: can_manage_members,
      spaces: Enum.map(visible_spaces, &Permissions.serialize_space/1),
      roles: Enum.map(roles, &Permissions.serialize_role/1),
      groups: groups,
      members: members,
      bindings: Enum.map(bindings, &Permissions.serialize_binding/1)
    })
  rescue
    error -> render_exception(conn, error)
  end

  defp load_agent_and_app_meta(actor, workspace_id) do
    agents =
      Repo.all(
        from a in Agent,
          join: b in Block,
          on: b.id == a.block_id and b.alive == true,
          where: a.workspace_id == ^workspace_id,
          select: {a, b}
      )

    apps =
      Repo.all(
        from a in App,
          join: b in Block,
          on: b.id == a.block_id and b.alive == true,
          where: a.workspace_id == ^workspace_id,
          select: {a, b}
      )

    Authz.with_cache(fn ->
      agent_map =
        for {agent, block} <- agents, Authz.can?(actor, :view, block), into: %{} do
          {agent.id,
           %{
             blockId: agent.block_id,
             agentAccessMode: agent.access_mode,
             agentConnected: not is_nil(agent.connection_id)
           }}
        end

      app_map =
        for {app, block} <- apps, Authz.can?(actor, :view, block), into: %{} do
          {app.id,
           %{
             blockId: app.block_id,
             appNetworkMode: app.network_mode
           }}
        end

      {agent_map, app_map}
    end)
  end

  def create_space(conn, %{"workspace_id" => workspace_id} = params) do
    workspace = Workspaces.get_workspace!(workspace_id)
    respond(conn, Permissions.create_space(conn.assigns.current_user, workspace, params), :space)
  rescue
    error -> render_exception(conn, error)
  end

  def update_space(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    space = Permissions.get_space!(workspace_id, id)
    respond(conn, Permissions.update_space(conn.assigns.current_user, space, params), :space)
  rescue
    error -> render_exception(conn, error)
  end

  def delete_space(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    space = Permissions.get_space!(workspace_id, id)
    respond_delete(conn, Permissions.delete_space(conn.assigns.current_user, space))
  rescue
    error -> render_exception(conn, error)
  end

  def create_role(conn, %{"workspace_id" => workspace_id} = params) do
    workspace = Workspaces.get_workspace!(workspace_id)
    respond(conn, Permissions.create_role(conn.assigns.current_user, workspace, params), :role)
  rescue
    error -> render_exception(conn, error)
  end

  def update_role(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    role = Permissions.get_role!(workspace_id, id)
    respond(conn, Permissions.update_role(conn.assigns.current_user, role, params), :role)
  rescue
    error -> render_exception(conn, error)
  end

  def delete_role(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    role = Permissions.get_role!(workspace_id, id)
    respond_delete(conn, Permissions.delete_role(conn.assigns.current_user, role))
  rescue
    error -> render_exception(conn, error)
  end

  def create_group(conn, %{"workspace_id" => workspace_id} = params) do
    workspace = Workspaces.get_workspace!(workspace_id)
    respond(conn, Permissions.create_group(conn.assigns.current_user, workspace, params), :group)
  rescue
    error -> render_exception(conn, error)
  end

  def update_group(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    group = Permissions.get_group!(workspace_id, id)
    respond(conn, Permissions.update_group(conn.assigns.current_user, group, params), :group)
  rescue
    error -> render_exception(conn, error)
  end

  def delete_group(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    group = Permissions.get_group!(workspace_id, id)
    respond_delete(conn, Permissions.delete_group(conn.assigns.current_user, group))
  rescue
    error -> render_exception(conn, error)
  end

  def add_group_member(conn, %{"workspace_id" => workspace_id, "id" => id, "userId" => user_id}) do
    group = Permissions.get_group!(workspace_id, id)

    respond(
      conn,
      Permissions.add_group_member(conn.assigns.current_user, group, user_id),
      :group_membership
    )
  rescue
    error -> render_exception(conn, error)
  end

  def remove_group_member(conn, %{
        "workspace_id" => workspace_id,
        "id" => id,
        "user_id" => user_id
      }) do
    group = Permissions.get_group!(workspace_id, id)

    respond_delete(
      conn,
      Permissions.remove_group_member(conn.assigns.current_user, group, user_id)
    )
  rescue
    error -> render_exception(conn, error)
  end

  def create_binding(conn, %{"workspace_id" => workspace_id} = params) do
    workspace = Workspaces.get_workspace!(workspace_id)

    respond(
      conn,
      Permissions.create_binding(conn.assigns.current_user, workspace, params),
      :binding
    )
  rescue
    error -> render_exception(conn, error)
  end

  def delete_binding(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    binding = Permissions.get_binding!(workspace_id, id)
    respond_delete(conn, Permissions.delete_binding(conn.assigns.current_user, binding))
  rescue
    error -> render_exception(conn, error)
  end

  def update_binding(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    binding = Permissions.get_binding!(workspace_id, id)

    respond(
      conn,
      Permissions.update_binding(conn.assigns.current_user, binding, params),
      :binding
    )
  rescue
    error -> render_exception(conn, error)
  end

  def add_member(conn, %{"workspace_id" => workspace_id} = params) do
    workspace = Workspaces.get_workspace!(workspace_id)

    respond(
      conn,
      Permissions.add_workspace_member(
        conn.assigns.current_user,
        workspace,
        params,
        Map.get(params, "accountType", "member"),
        Map.get(params, "status", "active")
      ),
      :membership
    )
  rescue
    error -> render_exception(conn, error)
  end

  def update_member(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    membership = Permissions.get_membership!(workspace_id, id)

    respond(
      conn,
      Permissions.update_workspace_member(
        conn.assigns.current_user,
        membership,
        params
      ),
      :membership
    )
  rescue
    error -> render_exception(conn, error)
  end

  def set_member_password(conn, %{
        "workspace_id" => workspace_id,
        "id" => id,
        "password" => password
      })
      when is_binary(password) do
    membership = Permissions.get_membership!(workspace_id, id)

    respond(
      conn,
      Permissions.set_member_password(conn.assigns.current_user, membership, password),
      :membership
    )
  rescue
    error -> render_exception(conn, error)
  end

  def delete_member(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    membership = Permissions.get_membership!(workspace_id, id)

    respond_delete(
      conn,
      Permissions.remove_workspace_member(conn.assigns.current_user, membership, params)
    )
  rescue
    error -> render_exception(conn, error)
  end

  def update_resource(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    resource = Permissions.get_resource!(workspace_id, id)

    respond(
      conn,
      Permissions.update_resource(conn.assigns.current_user, resource, params),
      :resource
    )
  rescue
    error -> render_exception(conn, error)
  end

  def resource_access(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    resource = Permissions.get_resource!(workspace_id, id)
    actor = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    payload =
      Authz.with_cache(fn ->
        authorize!(actor, :manage_resource_permissions, resource)

        bindings = Permissions.list_resource_bindings(workspace_id, id)
        inherited = Permissions.inherited_access_summary(actor, resource)

        bound_group_ids =
          bindings
          |> Enum.filter(&(&1.principal_type == "group"))
          |> MapSet.new(& &1.principal_id)

        can_browse? = Authz.can?(actor, :browse_member_directory, workspace)

        groups =
          Permissions.list_group_summaries(workspace_id)
          |> Enum.filter(fn group ->
            can_browse? or MapSet.member?(bound_group_ids, group.id)
          end)
          |> Enum.map(&%{id: &1.id, name: &1.name})

        bound_user_ids =
          bindings
          |> Enum.filter(&(&1.principal_type == "user"))
          |> Enum.map(& &1.principal_id)

        members =
          (People.search_share_targets(actor, resource, "", limit: 50) ++
             People.visible_by_ids(actor, resource, bound_user_ids))
          |> Enum.uniq_by(& &1.id)
          |> Enum.map(fn user ->
            %{
              id: user.id,
              userId: user.id,
              name: user.name,
              accountType: user.account_type,
              status: user.status
            }
          end)

        delegable_roles = Permissions.list_delegable_roles(actor, resource)
        delegable_ids = MapSet.new(delegable_roles, & &1.id)
        bound_role_ids = MapSet.new(bindings, & &1.role_id)

        roles =
          Permissions.list_roles(workspace_id)
          |> Enum.filter(
            &(MapSet.member?(delegable_ids, &1.id) or MapSet.member?(bound_role_ids, &1.id))
          )
          |> Enum.map(fn role ->
            role
            |> Permissions.serialize_role()
            |> Map.put(:delegable, MapSet.member?(delegable_ids, role.id))
          end)

        spaces =
          Permissions.list_spaces(workspace_id)
          |> Enum.filter(fn space ->
            space.id == resource.space_id or
              (space.kind == "personal" and space.owner_user_id == actor.id) or
              (space.kind == "shared" and Authz.can?(actor, :create_resource, space))
          end)
          |> Enum.map(fn space ->
            serialized = Permissions.serialize_space(space)

            if Authz.can?(actor, :view, space) do
              serialized
            else
              Map.put(serialized, :name, Permissions.visible_space_name(space, false))
            end
          end)

        %{
          resource: Permissions.serialize_resource(resource),
          canManagePermissions: true,
          spaces: spaces,
          roles: roles,
          groups: groups,
          members: members,
          bindings:
            Enum.map(bindings, fn binding ->
              binding
              |> Permissions.serialize_binding()
              |> Map.put(:canRemove, MapSet.member?(delegable_ids, binding.role_id))
            end),
          inheritedAccess: inherited,
          currentAccess: Authz.explain(actor, :view, resource)
        }
      end)

    json(conn, payload)
  rescue
    error -> render_exception(conn, error)
  end

  def resource_share(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    resource = Permissions.get_resource!(workspace_id, id)
    actor = conn.assigns.current_user
    workspace = Workspaces.get_workspace!(workspace_id)

    payload =
      Authz.with_cache(fn ->
        unless Authz.can?(actor, :share_resource, resource) or
                 Authz.can?(actor, :manage_resource_permissions, resource),
               do: raise(BackendWeb.ForbiddenError)

        can_manage = Authz.can?(actor, :manage_resource_permissions, resource)
        can_browse? = Authz.can?(actor, :browse_member_directory, workspace)
        inherited = Permissions.inherited_access_summary(actor, resource)

        bindings =
          Permissions.list_resource_bindings(workspace_id, id)
          |> Enum.filter(&(&1.principal_type in ["user", "group"]))

        bound_group_ids =
          bindings
          |> Enum.filter(&(&1.principal_type == "group"))
          |> MapSet.new(& &1.principal_id)

        groups =
          Permissions.list_group_summaries(workspace_id)
          |> Enum.filter(fn group ->
            can_browse? or MapSet.member?(bound_group_ids, group.id)
          end)

        bound_user_ids =
          bindings
          |> Enum.filter(&(&1.principal_type == "user"))
          |> Enum.map(& &1.principal_id)

        members =
          (People.search_share_targets(actor, resource, "", limit: 50) ++
             People.visible_by_ids(actor, resource, bound_user_ids))
          |> Enum.uniq_by(& &1.id)

        delegable_roles = Permissions.list_delegable_roles(actor, resource)
        delegable_ids = MapSet.new(delegable_roles, & &1.id)

        %{
          resource: Permissions.serialize_resource(resource),
          canManagePermissions: can_manage,
          roles: Enum.map(delegable_roles, &Permissions.serialize_role/1),
          groups: Enum.map(groups, &%{id: &1.id, name: &1.name}),
          members: Enum.map(members, &People.serialize/1),
          bindings:
            Enum.map(
              bindings,
              fn binding ->
                binding
                |> Permissions.serialize_binding()
                |> Map.put(
                  :canRemove,
                  MapSet.member?(delegable_ids, binding.role_id) and
                    (can_manage or binding.created_by_id == actor.id)
                )
              end
            ),
          inheritedAccess: inherited
        }
      end)

    json(conn, payload)
  rescue
    error -> render_exception(conn, error)
  end

  def resource_actions(conn, %{"workspace_id" => workspace_id, "id" => id}) do
    resource = Permissions.get_resource!(workspace_id, id)
    actor = conn.assigns.current_user
    authorize!(actor, :view, resource)

    can_manage = Authz.can?(actor, :manage_resource_permissions, resource)

    json(conn, %{
      canShare: can_manage or Authz.can?(actor, :share_resource, resource),
      canManagePermissions: can_manage
    })
  rescue
    error -> render_exception(conn, error)
  end

  def explain(conn, %{"workspace_id" => workspace_id, "id" => id} = params) do
    resource = Permissions.get_resource!(workspace_id, id)
    capability = parse_capability(Map.get(params, "capability", "view"))
    actor = conn.assigns.current_user

    subject =
      case Map.get(params, "userId") do
        nil ->
          actor

        user_id ->
          authorize!(actor, :manage_resource_permissions, resource)
          workspace_user = Accounts.get_workspace_user!(user_id)

          if workspace_user.workspace_id == workspace_id,
            do: workspace_user,
            else: raise(Ecto.NoResultsError)
      end

    json(conn, Authz.explain(subject, capability, resource))
  rescue
    error -> render_exception(conn, error)
  end

  defp respond(conn, {:ok, value}, type) do
    conn
    |> put_status(:created)
    |> json(%{type => serialize(type, value)})
  end

  defp respond(conn, {:error, reason}, _type), do: render_error(conn, reason)

  defp respond_delete(conn, {:ok, _value}), do: send_resp(conn, :no_content, "")
  defp respond_delete(conn, {:error, reason}), do: render_error(conn, reason)

  defp serialize(:space, value), do: Permissions.serialize_space(value)
  defp serialize(:role, value), do: Permissions.serialize_role(value)
  defp serialize(:group, value), do: Permissions.serialize_group(value)

  defp serialize(:binding, value),
    do: value |> Backend.Repo.preload(:role) |> Permissions.serialize_binding()

  defp serialize(:membership, value),
    do: Permissions.serialize_membership(value)

  defp serialize(:group_membership, value), do: %{groupId: value.group_id, userId: value.user_id}
  defp serialize(:resource, value), do: Permissions.serialize_resource(value)

  defp authorize!(user, capability, scope) do
    unless Authz.can?(user, capability, scope), do: raise(BackendWeb.ForbiddenError)
  end

  defp parse_capability(value) do
    Enum.find(Capabilities.all(), &(Atom.to_string(&1) == value)) ||
      raise ArgumentError, "unknown capability"
  end

  defp render_error(conn, %Ecto.Changeset{} = changeset) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{status: "error", errors: errors_on(changeset)})
  end

  defp render_error(conn, :forbidden),
    do:
      conn
      |> put_status(:forbidden)
      |> json(%{status: "error", code: "forbidden", error: "forbidden", requirements: []})

  defp render_error(conn, reason) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{status: "error", error: Atom.to_string(reason)})
  end

  defp render_exception(conn, %BackendWeb.ForbiddenError{}),
    do: render_error(conn, :forbidden)

  defp render_exception(conn, %Ecto.NoResultsError{}),
    do: conn |> put_status(:not_found) |> json(%{status: "error", error: "not found"})

  defp render_exception(conn, %Ecto.Query.CastError{}),
    do: conn |> put_status(:not_found) |> json(%{status: "error", error: "not found"})

  defp render_exception(conn, %ArgumentError{} = error),
    do:
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})

  defp render_exception(conn, %KeyError{} = error),
    do:
      conn
      |> put_status(:bad_request)
      |> json(%{status: "error", error: Exception.message(error)})

  defp render_exception(_conn, error), do: raise(error)

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
  end
end
