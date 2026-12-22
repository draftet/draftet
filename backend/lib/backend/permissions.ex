defmodule Backend.Permissions do
  import Bitwise
  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.Accounts.WorkspaceUser
  alias Backend.Events
  alias Backend.Messages.Conversation

  alias Backend.Permissions.{
    Capabilities,
    Group,
    GroupMembership,
    Role,
    RoleBinding,
    Space
  }

  alias Backend.Repo
  alias Backend.Workspaces.Workspace

  @attribute_keys %{
    "name" => :name,
    "description" => :description,
    "capabilities" => :capabilities,
    "spaceId" => :space_id,
    "space_id" => :space_id,
    "permissionMode" => :permission_mode,
    "permission_mode" => :permission_mode,
    "principalType" => :principal_type,
    "principal_type" => :principal_type,
    "principalId" => :principal_id,
    "principal_id" => :principal_id,
    "roleId" => :role_id,
    "role_id" => :role_id,
    "scopeType" => :scope_type,
    "scope_type" => :scope_type,
    "scopeId" => :scope_id,
    "scope_id" => :scope_id,
    "appliesToChildren" => :applies_to_children,
    "applies_to_children" => :applies_to_children
  }

  def bootstrap_workspace!(%Workspace{} = workspace) do
    space =
      %Space{workspace_id: workspace.id, kind: "shared"}
      |> Space.changeset(%{name: "General"})
      |> Repo.insert!()

    viewer =
      seed_role!(workspace.id, "viewer", "Viewer", "Can view content", Capabilities.viewer_mask())

    _editor =
      seed_role!(
        workspace.id,
        "editor",
        "Editor",
        "Can create and edit content",
        Capabilities.editor_mask()
      )

    _space_admin =
      seed_role!(
        workspace.id,
        "space_admin",
        "Space Admin",
        "Can administer a space and its content",
        Capabilities.space_admin_mask()
      )

    %RoleBinding{
      workspace_id: workspace.id,
      principal_type: "workspace_members",
      principal_id: workspace.id,
      role_id: viewer.id,
      scope_type: "space",
      scope_id: space.id
    }
    |> RoleBinding.changeset(%{applies_to_children: true})
    |> Repo.insert!(
      on_conflict: :nothing,
      conflict_target: [
        :workspace_id,
        :principal_type,
        :principal_id,
        :role_id,
        :scope_type,
        :scope_id
      ]
    )

    %RoleBinding{
      workspace_id: workspace.id,
      principal_type: "workspace_members",
      principal_id: workspace.id,
      role_id: viewer.id,
      scope_type: "workspace",
      scope_id: workspace.id
    }
    |> RoleBinding.changeset(%{applies_to_children: true})
    |> Repo.insert!(
      on_conflict: :nothing,
      conflict_target: [
        :workspace_id,
        :principal_type,
        :principal_id,
        :role_id,
        :scope_type,
        :scope_id
      ]
    )

    space
  end

  def first_shared_space!(workspace_id) do
    Repo.one!(
      from space in Space,
        where: space.workspace_id == ^workspace_id and space.kind == "shared",
        order_by: [asc: space.inserted_at, asc: space.id],
        limit: 1
    )
  end

  def ensure_bootstrapped!(%Workspace{} = workspace) do
    if Repo.exists?(
         from space in Space,
           where: space.workspace_id == ^workspace.id and space.kind == "shared"
       ) do
      first_shared_space!(workspace.id)
    else
      bootstrap_workspace!(workspace)
    end
  end

  def ensure_personal_space!(%Workspace{} = workspace, user_id) do
    Repo.get_by(Space, workspace_id: workspace.id, kind: "personal", owner_user_id: user_id) ||
      %Space{workspace_id: workspace.id, kind: "personal", owner_user_id: user_id}
      |> Space.changeset(%{name: "Private"})
      |> Repo.insert!()
  end

  def grant_initial_owner!(%Workspace{} = workspace, actor_id) do
    space = first_shared_space!(workspace.id)
    role = Repo.get_by!(Role, workspace_id: workspace.id, seed_key: "space_admin")

    %RoleBinding{
      workspace_id: workspace.id,
      principal_type: "user",
      principal_id: actor_id,
      role_id: role.id,
      scope_type: "space",
      scope_id: space.id,
      created_by_id: actor_id
    }
    |> RoleBinding.changeset(%{applies_to_children: true})
    |> Repo.insert!(
      on_conflict: :nothing,
      conflict_target: [
        :workspace_id,
        :principal_type,
        :principal_id,
        :role_id,
        :scope_type,
        :scope_id
      ]
    )
  end

  def list_spaces(workspace_id),
    do:
      Repo.all(
        from space in Space,
          where: space.workspace_id == ^workspace_id,
          order_by: [asc: space.kind, asc: space.name]
      )

  def list_shared_spaces(workspace_id),
    do:
      Repo.all(
        from space in Space,
          where: space.workspace_id == ^workspace_id and space.kind == "shared",
          order_by: [asc: space.name, asc: space.id]
      )

  def list_roles(workspace_id),
    do:
      Repo.all(from role in Role, where: role.workspace_id == ^workspace_id, order_by: role.name)

  def list_group_summaries(workspace_id) do
    Repo.all(
      from group in Group,
        where: group.workspace_id == ^workspace_id,
        order_by: group.name,
        select: %{id: group.id, name: group.name, description: group.description}
    )
  end

  def list_groups(workspace_id) do
    Repo.all(
      from group in Group,
        where: group.workspace_id == ^workspace_id,
        order_by: group.name,
        preload: [memberships: :user]
    )
  end

  def list_bindings(workspace_id, scope_types \\ nil) do
    query =
      from binding in RoleBinding,
        where: binding.workspace_id == ^workspace_id,
        order_by: [asc: binding.scope_type, asc: binding.scope_id, asc: binding.inserted_at],
        preload: [:role]

    query =
      if is_list(scope_types),
        do: where(query, [binding], binding.scope_type in ^scope_types),
        else: query

    Repo.all(query)
  end

  def list_space_bindings(_workspace_id, []), do: []

  def list_space_bindings(workspace_id, space_ids) when is_list(space_ids) do
    Repo.all(
      from binding in RoleBinding,
        where:
          binding.workspace_id == ^workspace_id and binding.scope_type == "space" and
            binding.scope_id in ^space_ids,
        order_by: [asc: binding.scope_id, asc: binding.inserted_at],
        preload: [:role]
    )
  end

  def list_members(workspace_id) do
    Repo.all(
      from membership in WorkspaceUser,
        where: membership.workspace_id == ^workspace_id,
        order_by: [asc: membership.inserted_at, asc: membership.id]
    )
  end

  def list_resource_bindings(workspace_id, resource_id) do
    Repo.all(
      from binding in RoleBinding,
        where:
          binding.workspace_id == ^workspace_id and binding.scope_type == "resource" and
            binding.scope_id == ^resource_id,
        order_by: [asc: binding.inserted_at, asc: binding.id],
        preload: [:role]
    )
  end

  def list_delegable_roles(actor, scope) do
    workspace_id =
      case scope do
        %Workspace{id: id} -> id
        %{workspace_id: id} -> id
      end

    roles = list_roles(workspace_id)
    owner? = Backend.Workspaces.owner?(actor.id, workspace_id)
    delegable_roles_for_scope(actor, scope, roles, owner?)
  end

  @doc "Filters preloaded `roles` to those `actor` may delegate on `scope`, avoiding N+1 queries."
  def delegable_roles_for_scope(_actor, _scope, roles, true), do: roles

  def delegable_roles_for_scope(actor, scope, roles, false) do
    actor_mask = Backend.Authz.effective_capability_mask(actor, scope)
    workspace_bits = Capabilities.mask(Capabilities.workspace())

    Enum.filter(roles, fn role ->
      effective_role_mask =
        case scope do
          %Workspace{} -> role.capability_mask
          _ -> role.capability_mask &&& bnot(workspace_bits)
        end

      (actor_mask &&& effective_role_mask) == effective_role_mask
    end)
  end

  def personal_content_summary(%WorkspaceUser{} = membership) do
    roots = personal_space_roots(membership.workspace_id, membership.id)

    # Only how much: what's in it is the member's alone.
    %{rootCount: length(roots)}
  end

  @doc "Personal space root page counts per owner user ID in a single aggregate query."
  def personal_content_counts(workspace_id) do
    Repo.all(
      from space in Space,
        join: block in Block,
        on: block.space_id == space.id and is_nil(block.parent_id),
        where: space.workspace_id == ^workspace_id and space.kind == "personal",
        group_by: space.owner_user_id,
        select: {space.owner_user_id, count(block.id)}
    )
    |> Map.new()
  end

  @doc """
  Summarizes where `resource` inherits access from (its Space, any restricted boundary,
  app boundary, and active inherited bindings) for the Page Access UI, scoped to what `actor`
  is allowed to view (redacting hidden ancestor/app titles and directory-restricted names).
  """
  def inherited_access_summary(actor, %Conversation{} = conversation) do
    Backend.Authz.with_cache(fn ->
      case Repo.get_by(Block, id: conversation.id, workspace_id: conversation.workspace_id) do
        %Block{} = block ->
          inherited_access_summary(actor, block)

        nil ->
          space = Repo.get!(Space, conversation.space_id)
          can_view_space? = Backend.Authz.can?(actor, :view, space)
          visible_space_name = visible_space_name(space, can_view_space?)

          inherited =
            if conversation.permission_mode == "inherit" do
              Repo.all(
                from b in RoleBinding,
                  where:
                    b.workspace_id == ^conversation.workspace_id and b.scope_type == "space" and
                      b.scope_id == ^space.id,
                  order_by: [asc: b.inserted_at, asc: b.id],
                  preload: [:role]
              )
              |> Enum.map(&{&1, "space", space.id, visible_space_name})
            else
              []
            end

          restricted_by =
            if conversation.permission_mode == "restricted",
              do: %{id: conversation.id, title: "This channel", isSelf: true},
              else: nil

          build_inherited_summary(
            actor,
            conversation,
            conversation.workspace_id,
            space,
            can_view_space?,
            conversation.permission_mode,
            restricted_by,
            nil,
            inherited
          )
      end
    end)
  end

  def inherited_access_summary(actor, %Block{} = block) do
    Backend.Authz.with_cache(fn ->
      Backend.Authz.preload_blocks([block])
      resource = Backend.Authz.authorization_resource(block)
      space = Repo.get!(Space, resource.space_id)
      can_view_space? = Backend.Authz.can?(actor, :view, space)
      visible_space_name = visible_space_name(space, can_view_space?)
      ancestors = Backend.Authz.resource_ancestors(resource)

      # Ancestors are ordered [self, parent, grandparent, ...].
      boundary_index = Enum.find_index(ancestors, &(&1.permission_mode == "restricted"))

      {restricted_by, inherited_ancestors, inherits_space?} =
        case boundary_index do
          0 ->
            {%{id: resource.id, title: block_display_title(resource), isSelf: true}, [], false}

          idx when is_integer(idx) ->
            boundary = Enum.at(ancestors, idx)
            above = Enum.slice(ancestors, 1..idx)

            boundary_title =
              if Backend.Authz.can?(actor, :view, boundary),
                do: block_display_title(boundary),
                else: "Restricted parent page"

            {%{id: boundary.id, title: boundary_title, isSelf: false}, above, false}

          nil ->
            above = Enum.drop(ancestors, 1)
            {nil, above, true}
        end

      app_boundary =
        case Backend.Authz.app_ancestor(resource) do
          {app, _below} ->
            title =
              if Backend.Authz.can?(actor, :view, app),
                do: block_display_title(app),
                else: "Parent app"

            %{id: app.id, title: title}

          nil ->
            nil
        end

      ancestor_ids = Enum.map(inherited_ancestors, & &1.id)
      ancestors_by_id = Map.new(inherited_ancestors, &{&1.id, &1})

      ancestor_bindings =
        if ancestor_ids == [] do
          []
        else
          Repo.all(
            from b in RoleBinding,
              where:
                b.workspace_id == ^resource.workspace_id and b.scope_type == "resource" and
                  b.scope_id in ^ancestor_ids and b.applies_to_children == true,
              order_by: [asc: b.inserted_at, asc: b.id],
              preload: [:role]
          )
          |> Enum.map(fn b ->
            src = Map.fetch!(ancestors_by_id, b.scope_id)

            src_name =
              if Backend.Authz.can?(actor, :view, src),
                do: block_display_title(src),
                else: "Parent page"

            {b, "ancestor", src.id, src_name}
          end)
        end

      space_bindings =
        if inherits_space? do
          Repo.all(
            from b in RoleBinding,
              where:
                b.workspace_id == ^resource.workspace_id and b.scope_type == "space" and
                  b.scope_id == ^space.id,
              order_by: [asc: b.inserted_at, asc: b.id],
              preload: [:role]
          )
          |> Enum.map(&{&1, "space", space.id, visible_space_name})
        else
          []
        end

      build_inherited_summary(
        actor,
        resource,
        resource.workspace_id,
        space,
        can_view_space?,
        resource.permission_mode,
        restricted_by,
        app_boundary,
        ancestor_bindings ++ space_bindings
      )
    end)
  end

  @doc false
  def visible_space_name(%Space{name: name}, true), do: name
  def visible_space_name(%Space{kind: "personal"}, false), do: "Personal space"
  def visible_space_name(%Space{}, false), do: "Workspace space"

  defp build_inherited_summary(
         actor,
         resource,
         workspace_id,
         space,
         can_view_space?,
         permission_mode,
         restricted_by,
         app_boundary,
         entries
       ) do
    workspace = %Workspace{id: workspace_id}
    can_browse? = Backend.Authz.can?(actor, :browse_member_directory, workspace)

    user_ids =
      for {%RoleBinding{principal_type: "user", principal_id: id}, _, _, _} <- entries,
          uniq: true,
          do: id

    user_ids =
      if space.kind == "personal" and is_binary(space.owner_user_id),
        do: Enum.uniq([space.owner_user_id | user_ids]),
        else: user_ids

    group_ids =
      for {%RoleBinding{principal_type: "group", principal_id: id}, _, _, _} <- entries,
          uniq: true,
          do: id

    visible_user_ids =
      if can_browse? or user_ids == [] do
        MapSet.new(user_ids)
      else
        visible = Backend.People.visible_by_ids(actor, resource, user_ids) |> Enum.map(& &1.id)
        MapSet.new([actor.id | visible])
      end

    allowed_user_ids = Enum.filter(user_ids, &MapSet.member?(visible_user_ids, &1))

    users_by_id =
      if allowed_user_ids == [] do
        %{}
      else
        Repo.all(
          from u in WorkspaceUser,
            where: u.workspace_id == ^workspace_id and u.id in ^allowed_user_ids,
            select: {u.id, u.name}
        )
        |> Map.new()
      end

    actor_group_ids =
      if can_browse? or group_ids == [] do
        MapSet.new(group_ids)
      else
        Repo.all(
          from gm in GroupMembership,
            where:
              gm.workspace_id == ^workspace_id and gm.user_id == ^actor.id and
                gm.group_id in ^group_ids,
            select: gm.group_id
        )
        |> MapSet.new()
      end

    allowed_group_ids = Enum.filter(group_ids, &MapSet.member?(actor_group_ids, &1))

    groups_by_id =
      if allowed_group_ids == [] do
        %{}
      else
        Repo.all(
          from g in Group,
            where: g.workspace_id == ^workspace_id and g.id in ^allowed_group_ids,
            select: {g.id, g.name}
        )
        |> Map.new()
      end

    personal_owner =
      if space.kind == "personal" and is_binary(space.owner_user_id) do
        name =
          if MapSet.member?(visible_user_ids, space.owner_user_id),
            do: Map.get(users_by_id, space.owner_user_id) || "Space owner",
            else: "Space owner"

        %{id: space.owner_user_id, name: name}
      else
        nil
      end

    bindings =
      Enum.map(entries, fn {binding, source_type, source_id, source_name} ->
        principal_name =
          case binding.principal_type do
            "workspace_members" ->
              "Everyone in workspace"

            "group" ->
              if MapSet.member?(actor_group_ids, binding.principal_id),
                do: Map.get(groups_by_id, binding.principal_id) || "Group",
                else: "A workspace group"

            "user" ->
              if MapSet.member?(visible_user_ids, binding.principal_id),
                do: Map.get(users_by_id, binding.principal_id) || "User",
                else: "A workspace member"

            _ ->
              "Principal"
          end

        %{
          id: binding.id,
          principalType: binding.principal_type,
          principalId: binding.principal_id,
          principalName: principal_name,
          roleId: binding.role_id,
          roleName: binding.role.name,
          sourceType: source_type,
          sourceId: source_id,
          sourceName: source_name
        }
      end)

    serialized_space =
      space
      |> serialize_space()
      |> Map.put(:name, visible_space_name(space, can_view_space?))

    %{
      space: serialized_space,
      permissionMode: permission_mode,
      restrictedBy: restricted_by,
      appBoundary: app_boundary,
      personalOwner: personal_owner,
      bindings: bindings
    }
  end

  defp block_display_title(%Block{text: text}) when is_binary(text) do
    case String.trim(text) do
      "" -> "Untitled"
      trimmed -> trimmed
    end
  end

  defp block_display_title(_), do: "Untitled"

  def create_space(actor, %Workspace{} = workspace, attrs) do
    with :ok <- authorize_workspace(actor, workspace, :manage_space) do
      mutate(workspace.id, actor.id, "space.created", "space", nil, nil, fn ->
        space =
          %Space{workspace_id: workspace.id, kind: "shared"}
          |> Space.changeset(normalize_keys(attrs))
          |> Repo.insert!()

        role = Repo.get_by!(Role, workspace_id: workspace.id, seed_key: "space_admin")

        %RoleBinding{
          workspace_id: workspace.id,
          principal_type: "user",
          principal_id: actor.id,
          role_id: role.id,
          scope_type: "space",
          scope_id: space.id,
          created_by_id: actor.id
        }
        |> RoleBinding.changeset(%{applies_to_children: true})
        |> Repo.insert!()
        # The creator administers it: whoever holds the bindings learns of it.
        |> then(&Backend.PageSync.note_access_change!(workspace.id, [], [&1.id]))

        space
      end)
    end
  end

  def update_space(actor, %Space{kind: "shared"} = space, attrs) do
    with :ok <- authorize_space(actor, space, :manage_space) do
      before = serialize_space(space)

      mutate(space.workspace_id, actor.id, "space.updated", "space", space.id, before, fn ->
        space |> Space.changeset(normalize_keys(attrs)) |> Repo.update!()
      end)
    end
  end

  def update_space(_actor, %Space{kind: "personal"}, _attrs), do: {:error, :personal_space}

  def delete_space(actor, %Space{kind: "shared"} = space) do
    with :ok <- authorize_space(actor, space, :manage_space),
         :ok <- unused_space(space) do
      before = serialize_space(space)

      mutate(space.workspace_id, actor.id, "space.deleted", "space", space.id, before, fn ->
        Repo.delete_all(
          from binding in RoleBinding,
            where: binding.scope_type == "space" and binding.scope_id == ^space.id
        )

        Repo.delete!(space)
      end)
    end
  end

  def delete_space(_actor, %Space{kind: "personal"}), do: {:error, :personal_space}

  def create_role(actor, %Workspace{} = workspace, attrs) do
    with :ok <- authorize_workspace(actor, workspace, :manage_roles),
         {:ok, mask} <- capability_mask(attrs),
         :ok <- validate_delegation(actor, workspace, mask) do
      mutate(workspace.id, actor.id, "role.created", "role", nil, nil, fn ->
        %Role{workspace_id: workspace.id}
        |> Role.changeset(attrs |> normalize_keys() |> Map.put(:capability_mask, mask))
        |> Repo.insert!()
      end)
    end
  end

  def update_role(actor, %Role{} = role, attrs) do
    workspace = Repo.get!(Workspace, role.workspace_id)

    with :ok <- authorize_workspace(actor, workspace, :manage_roles),
         {:ok, mask} <- capability_mask(attrs, role.capability_mask),
         :ok <- validate_delegation(actor, workspace, role.capability_mask),
         :ok <- validate_delegation(actor, workspace, mask) do
      before = serialize_role(role)

      mutate(role.workspace_id, actor.id, "role.updated", "role", role.id, before, fn ->
        bindings = if mask != role.capability_mask, do: where_binding(role_id: role.id), else: []

        changing_access(role.workspace_id, bindings, fn ->
          role
          |> Role.changeset(attrs |> normalize_keys() |> Map.put(:capability_mask, mask))
          |> Repo.update!()
        end)
      end)
    end
  end

  def delete_role(actor, %Role{} = role) do
    workspace = Repo.get!(Workspace, role.workspace_id)

    with :ok <- authorize_workspace(actor, workspace, :manage_roles),
         :ok <- validate_delegation(actor, workspace, role.capability_mask),
         :ok <- unused_role(role) do
      before = serialize_role(role)

      mutate(role.workspace_id, actor.id, "role.deleted", "role", role.id, before, fn ->
        Repo.delete!(role)
      end)
    end
  end

  def create_group(actor, %Workspace{} = workspace, attrs) do
    with :ok <- authorize_workspace(actor, workspace, :manage_groups) do
      mutate(workspace.id, actor.id, "group.created", "group", nil, nil, fn ->
        %Group{workspace_id: workspace.id}
        |> Group.changeset(normalize_keys(attrs))
        |> Repo.insert!()
      end)
    end
  end

  def update_group(actor, %Group{} = group, attrs) do
    workspace = Repo.get!(Workspace, group.workspace_id)

    with :ok <- authorize_workspace(actor, workspace, :manage_groups) do
      before = serialize_group(group)

      mutate(group.workspace_id, actor.id, "group.updated", "group", group.id, before, fn ->
        updated = group |> Group.changeset(normalize_keys(attrs)) |> Repo.update!()

        if updated.name != group.name do
          members =
            Repo.all(from m in GroupMembership, where: m.group_id == ^group.id, select: m.user_id)

          Backend.PageSync.note_access_change!(group.workspace_id, members, [])
        end

        updated
      end)
    end
  end

  @doc "The groups `user` belongs to in their workspace: `[%{id, name}]` sorted by name."
  def list_user_groups(%WorkspaceUser{id: user_id, workspace_id: workspace_id}) do
    Repo.all(
      from membership in GroupMembership,
        join: group in Group,
        on: group.id == membership.group_id and group.workspace_id == ^workspace_id,
        where: membership.workspace_id == ^workspace_id and membership.user_id == ^user_id,
        order_by: [asc: group.name, asc: group.id],
        select: %{id: group.id, name: group.name}
    )
  end

  def delete_group(actor, %Group{} = group) do
    workspace = Repo.get!(Workspace, group.workspace_id)

    with :ok <- authorize_workspace(actor, workspace, :manage_groups) do
      before = serialize_group(group)

      mutate(group.workspace_id, actor.id, "group.deleted", "group", group.id, before, fn ->
        members =
          Repo.all(from m in GroupMembership, where: m.group_id == ^group.id, select: m.user_id)

        changing_access(group.workspace_id, group_bindings(group), [changed: members], fn ->
          Repo.delete_all(
            from binding in RoleBinding,
              where: binding.principal_type == "group" and binding.principal_id == ^group.id
          )

          Repo.delete!(group)
        end)
      end)
    end
  end

  def add_group_member(actor, %Group{} = group, user_id) do
    workspace = Repo.get!(Workspace, group.workspace_id)

    with :ok <- authorize_workspace(actor, workspace, :manage_groups),
         :ok <- ensure_active_member(group.workspace_id, user_id) do
      mutate(group.workspace_id, actor.id, "group.member_added", "group", group.id, nil, fn ->
        changing_access(
          group.workspace_id,
          group_bindings(group),
          [losers: :none, changed: [user_id]],
          fn ->
            %GroupMembership{
              workspace_id: group.workspace_id,
              group_id: group.id,
              user_id: user_id,
              created_by_id: actor.id
            }
            |> GroupMembership.changeset(%{})
            |> Repo.insert!()
          end
        )
      end)
    end
  end

  def remove_group_member(actor, %Group{} = group, user_id) do
    workspace = Repo.get!(Workspace, group.workspace_id)

    with :ok <- authorize_workspace(actor, workspace, :manage_groups),
         %GroupMembership{} = membership <-
           Repo.get_by(GroupMembership, group_id: group.id, user_id: user_id) do
      mutate(group.workspace_id, actor.id, "group.member_removed", "group", group.id, nil, fn ->
        changing_access(
          group.workspace_id,
          group_bindings(group),
          [losers: [user_id], changed: [user_id]],
          fn ->
            Repo.delete!(membership)
          end
        )
      end)
    else
      nil -> {:error, :not_found}
      other -> other
    end
  end

  def add_workspace_member(
        actor,
        %Workspace{} = workspace,
        attrs,
        account_type \\ "member",
        status \\ "active"
      ) do
    email = Map.get(attrs, "email", Map.get(attrs, :email))
    password = Map.get(attrs, "password", Map.get(attrs, :password))
    existing = if email, do: Backend.Accounts.get_workspace_user_by_email(workspace.id, email)

    with :ok <- authorize_workspace(actor, workspace, :invite_members),
         :ok <- authorize_owner_creation(actor, workspace, account_type),
         :ok <- authorize_initial_password(actor, workspace, password, status),
         :ok <- validate_account_type(account_type),
         :ok <- validate_initial_membership_status(status),
         :ok <- validate_membership_addition(existing, status) do
      mutate(
        workspace.id,
        actor.id,
        "workspace.member_added",
        "workspace_membership",
        nil,
        nil,
        fn ->
          workspace_user =
            case Backend.Accounts.create_workspace_user(workspace, %{
                   name: Map.get(attrs, "name", Map.get(attrs, :name, email)),
                   email: email,
                   account_type: account_type,
                   invited_by_id: actor.id,
                   source: if(status == "invited", do: "invite", else: "manual"),
                   status: status
                 }) do
              {:ok, value} -> value
              {:error, changeset} -> Repo.rollback(changeset)
            end

          if account_type != "guest" and status == "active",
            do: ensure_personal_space!(workspace, workspace_user.id)

          if password, do: put_password!(workspace_user, password)

          workspace_user
        end
      )
    end
  end

  @doc """
  Sets a member's password, so they can sign in with it. Signs them out everywhere unless they
  set their own. Needs `manage_workspace`; an owner's password only an owner can set.
  """
  def set_member_password(actor, %WorkspaceUser{} = membership, password) do
    workspace = Repo.get!(Workspace, membership.workspace_id)

    with :ok <- authorize_workspace(actor, workspace, :manage_workspace),
         :ok <- authorize_password_target(actor, membership),
         :ok <- validate_active_member(membership) do
      mutate(
        workspace.id,
        actor.id,
        "workspace.member_password_set",
        "workspace_membership",
        membership.id,
        serialize_membership(membership),
        fn ->
          put_password!(membership, password)

          if membership.id != actor.id do
            Backend.Realtime.disconnect_workspace_user_sessions(membership.id)
            Backend.Accounts.revoke_workspace_sessions(membership.id)
          end

          membership
        end
      )
    end
  end

  defp put_password!(workspace_user, password) do
    case Backend.Accounts.put_password(workspace_user, password) do
      {:ok, _workspace_user} -> :ok
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  # Giving a new member a password lets the creator sign in as them: an administrator's call.
  defp authorize_initial_password(_actor, _workspace, password, _status)
       when password in [nil, ""],
       do: :ok

  defp authorize_initial_password(actor, workspace, _password, "active"),
    do: authorize_workspace(actor, workspace, :manage_workspace)

  defp authorize_initial_password(_actor, _workspace, _password, _status),
    do: {:error, :password_requires_active_member}

  defp authorize_password_target(%WorkspaceUser{id: id}, %WorkspaceUser{id: id}), do: :ok

  defp authorize_password_target(%WorkspaceUser{account_type: actor_type}, %WorkspaceUser{
         account_type: "owner"
       })
       when actor_type != "owner",
       do: {:error, :forbidden}

  defp authorize_password_target(_actor, _membership), do: :ok

  defp validate_active_member(%WorkspaceUser{status: "active"}), do: :ok
  defp validate_active_member(_membership), do: {:error, :password_requires_active_member}

  # Only an existing workspace owner can create an owner account.
  defp authorize_owner_creation(actor, workspace, "owner") do
    if Backend.Workspaces.owner?(actor.id, workspace.id), do: :ok, else: {:error, :forbidden}
  end

  defp authorize_owner_creation(_actor, _workspace, _account_type), do: :ok

  # Only an existing workspace owner can promote someone to owner or modify/remove an owner.
  defp authorize_member_target(actor, %WorkspaceUser{} = membership, target_account_type) do
    involves_owner? = membership.account_type == "owner" or target_account_type == "owner"

    if involves_owner? and not Backend.Workspaces.owner?(actor.id, membership.workspace_id),
      do: {:error, :forbidden},
      else: :ok
  end

  def update_workspace_member(actor, %WorkspaceUser{} = membership, account_type)
      when is_binary(account_type) do
    update_workspace_member(actor, membership, %{"accountType" => account_type})
  end

  def update_workspace_member(actor, %WorkspaceUser{} = membership, attrs) when is_map(attrs) do
    workspace = Repo.get!(Workspace, membership.workspace_id)

    account_type =
      Map.get(attrs, "accountType", Map.get(attrs, :account_type, membership.account_type))

    status = Map.get(attrs, "status", Map.get(attrs, :status, membership.status))

    with :ok <- authorize_workspace(actor, workspace, :manage_workspace),
         :ok <- authorize_member_target(actor, membership, account_type),
         :ok <- validate_account_type(account_type),
         :ok <- validate_membership_status(status),
         :ok <- validate_membership_transition(membership.status, status) do
      before = serialize_membership(membership)

      mutate(
        workspace.id,
        actor.id,
        "workspace.member_updated",
        "workspace_membership",
        membership.id,
        before,
        fn ->
          retained_type = if status == "active", do: account_type, else: nil
          preserve_owner_locked!(membership, retained_type)

          if status == "removed" and membership.status != "removed" do
            clear_member_assignments!(workspace.id, membership.id)
          end

          updated =
            membership
            |> Ecto.Changeset.change(
              account_type: account_type,
              status: status,
              joined_at:
                if(status == "active" and is_nil(membership.joined_at),
                  do: DateTime.utc_now(),
                  else: membership.joined_at
                )
            )
            |> Repo.update!()

          if status != "active" do
            Backend.CliAuth.revoke_all_user_tokens(membership.id)
            Backend.Realtime.disconnect_workspace_user_sessions(membership.id)

            Backend.Accounts.revoke_workspace_sessions(membership.id,
              actor_user_id: actor.id,
              reason: status
            )
          end

          if account_type != "guest" and status == "active",
            do: ensure_personal_space!(workspace, membership.id)

          # Owners see everything, guests get no workspace-wide grants.
          cond do
            account_type != membership.account_type and status == "active" ->
              Backend.PageSync.reset!(updated)

            status != membership.status ->
              Backend.PageSync.note_access_change!(workspace.id, [membership.id])

            true ->
              :ok
          end

          updated
        end
      )
    end
  end

  def remove_workspace_member(actor, %WorkspaceUser{} = membership, _attrs \\ %{}) do
    workspace = Repo.get!(Workspace, membership.workspace_id)

    with :ok <- authorize_workspace(actor, workspace, :manage_workspace),
         :ok <- authorize_member_target(actor, membership, membership.account_type) do
      before = serialize_membership(membership)

      mutate(
        workspace.id,
        actor.id,
        "workspace.member_removed",
        "workspace_membership",
        membership.id,
        before,
        fn ->
          preserve_owner_locked!(membership, nil)
          clear_member_assignments!(workspace.id, membership.id)
          Backend.CliAuth.revoke_all_user_tokens(membership.id)
          Backend.Realtime.disconnect_workspace_user_sessions(membership.id)

          Backend.Accounts.revoke_workspace_sessions(membership.id,
            actor_user_id: actor.id,
            reason: :member_removed
          )

          removed =
            membership
            |> Ecto.Changeset.change(status: "removed")
            |> Repo.update!()

          Backend.PageSync.note_access_change!(workspace.id, [membership.id])
          removed
        end
      )
    end
  end

  def create_binding(actor, %Workspace{} = workspace, attrs) do
    attrs = normalize_keys(attrs)

    with :ok <- validate_binding_refs(workspace.id, attrs),
         :ok <- authorize_binding_scope(actor, workspace, attrs.scope_type, attrs.scope_id),
         :ok <- validate_resource_share_mutation(actor, workspace, attrs, nil),
         :ok <- validate_binding_delegation(actor, workspace, attrs) do
      mutate(workspace.id, actor.id, "role_binding.created", "role_binding", nil, nil, fn ->
        changing_access(workspace.id, [attrs], [losers: :none], fn ->
          binding =
            %RoleBinding{
              workspace_id: workspace.id,
              principal_type: attrs.principal_type,
              principal_id: attrs.principal_id,
              role_id: attrs.role_id,
              scope_type: attrs.scope_type,
              scope_id: attrs.scope_id,
              created_by_id: actor.id
            }
            |> RoleBinding.changeset(%{
              applies_to_children: Map.get(attrs, :applies_to_children, true)
            })
            |> Repo.insert!()

          if binding.scope_type == "resource" do
            Events.after_commit(fn ->
              Backend.Notifications.Triggers.on_resource_shared(actor, binding)
            end)
          end

          binding
        end)
      end)
    end
  end

  def delete_binding(actor, %RoleBinding{} = binding) do
    workspace = Repo.get!(Workspace, binding.workspace_id)
    role = Repo.preload(binding, :role).role

    scope =
      case binding.scope_type do
        "workspace" -> workspace
        "space" -> get_space!(workspace.id, binding.scope_id)
        "resource" -> get_resource!(workspace.id, binding.scope_id)
      end

    with :ok <- authorize_binding_scope(actor, workspace, binding.scope_type, binding.scope_id),
         :ok <- validate_resource_share_mutation(actor, workspace, binding, binding),
         :ok <- validate_delegation(actor, scope, role.capability_mask) do
      before = serialize_binding(Repo.preload(binding, :role))

      mutate(
        binding.workspace_id,
        actor.id,
        "role_binding.deleted",
        "role_binding",
        binding.id,
        before,
        fn ->
          changing_access(binding.workspace_id, [binding], fn -> Repo.delete!(binding) end)
        end
      )
    end
  end

  def update_binding(actor, %RoleBinding{} = binding, attrs) do
    workspace = Repo.get!(Workspace, binding.workspace_id)
    attrs = normalize_keys(attrs)
    role_id = Map.get(attrs, :role_id, binding.role_id)
    applies_to_children = Map.get(attrs, :applies_to_children, binding.applies_to_children)

    binding = Repo.preload(binding, :role)
    role = Repo.get_by(Role, id: role_id, workspace_id: workspace.id)

    scope =
      case binding.scope_type do
        "workspace" -> workspace
        "space" -> get_space!(workspace.id, binding.scope_id)
        "resource" -> get_resource!(workspace.id, binding.scope_id)
      end

    with true <-
           binding.scope_type in ["workspace", "space", "resource"] || {:error, :invalid_scope},
         %Role{} <- role,
         :ok <- authorize_binding_scope(actor, workspace, binding.scope_type, binding.scope_id),
         :ok <- validate_resource_share_mutation(actor, workspace, binding, binding),
         :ok <- validate_delegation(actor, scope, binding.role.capability_mask),
         :ok <- validate_delegation(actor, scope, role.capability_mask) do
      before = serialize_binding(binding)

      mutate(
        binding.workspace_id,
        actor.id,
        "role_binding.updated",
        "role_binding",
        binding.id,
        before,
        fn ->
          changing_access(binding.workspace_id, [binding], fn ->
            binding
            |> Ecto.Changeset.change(role_id: role_id)
            |> RoleBinding.changeset(%{
              applies_to_children: applies_to_children
            })
            |> Repo.update!()
          end)
        end
      )
    else
      nil -> {:error, :invalid_role}
      other -> other
    end
  end

  def set_resource_permission_mode(actor, %Block{} = block, mode)
      when mode in ["inherit", "restricted"] do
    with true <-
           Backend.Authz.can?(actor, :manage_resource_permissions, block) || {:error, :forbidden} do
      before = %{"permissionMode" => block.permission_mode}

      mutate(
        block.workspace_id,
        actor.id,
        "resource.inheritance_changed",
        "resource",
        block.id,
        before,
        fn ->
          changing_access(
            block.workspace_id,
            [%{scope_type: "resource", scope_id: block.id}],
            fn ->
              updated = block |> Ecto.Changeset.change(permission_mode: mode) |> Repo.update!()
              if updated.table_row, do: Backend.Tables.sync_row_pages!([updated.id])
              updated
            end
          )
        end
      )
    end
  end

  def update_resource(actor, %Block{} = block, attrs) do
    mode = value(attrs, :permission_mode) || block.permission_mode
    space_id = value(attrs, :space_id) || block.space_id
    space_changed? = space_id != block.space_id

    with true <-
           block.type in [:page, :table, :conversation, :agent, :app] ||
             {:error, :invalid_resource},
         true <- mode in ["inherit", "restricted"] || {:error, :invalid_permission_mode},
         true <-
           Backend.Authz.can?(actor, :manage_resource_permissions, block) ||
             {:error, :forbidden},
         %Space{} = target_space <-
           Repo.get_by(Space, id: space_id, workspace_id: block.workspace_id),
         :ok <- authorize_target_space(actor, target_space, space_changed?) do
      before = serialize_resource_location(block)

      mutate(
        block.workspace_id,
        actor.id,
        "resource.permissions_updated",
        "resource",
        block.id,
        before,
        fn ->
          changing_access(
            block.workspace_id,
            [%{scope_type: "resource", scope_id: block.id}],
            fn ->
              subtree =
                Backend.Blocks.list_page_subtree_changed(block.workspace_id, block.id,
                  branches: true
                )

              target_parent_id =
                if space_changed?, do: detach_from_parent!(block, actor.id), else: block.parent_id

              if space_changed? do
                if block.parent_id do
                  block
                  |> Block.system_changeset(%{parent_id: nil, updated_by: actor.id})
                  |> Repo.update!()
                end

                subtree_ids = Enum.map(subtree, & &1.id)
                now = DateTime.utc_now()

                # Moving a tree is one relational change: every block must point at the
                # new Space before the root is reloaded. A single statement also keeps
                # the composite parent/Space foreign key valid at statement boundaries.
                from(candidate in Block, where: candidate.id in ^subtree_ids)
                |> Repo.update_all(
                  set: [space_id: space_id, updated_by: actor.id, updated_at: now]
                )

                conversation_ids =
                  subtree
                  |> Enum.filter(&(&1.type == :conversation))
                  |> Enum.map(& &1.id)

                if conversation_ids != [] do
                  from(conversation in Conversation, where: conversation.id in ^conversation_ids)
                  |> Repo.update_all(
                    set: [
                      space_id: space_id,
                      updated_at: DateTime.utc_now()
                    ]
                  )
                end
              end

              updated =
                Repo.get!(Block, block.id)
                |> Block.system_changeset(%{
                  space_id: space_id,
                  permission_mode: mode,
                  parent_id: target_parent_id
                })
                |> Repo.update!()

              if updated.table_row, do: Backend.Tables.sync_row_pages!([updated.id])

              if space_changed?, do: sync_personal_sidebar!(updated, actor, subtree)

              Backend.Events.after_commit(fn ->
                Backend.Search.sync_resource_subtree(updated.workspace_id, updated.id)
              end)

              updated
            end
          )
        end
      )
    else
      nil -> {:error, :invalid_space}
      error -> error
    end
  end

  def update_resource(actor, %Conversation{kind: "channel"} = conversation, attrs) do
    mode = value(attrs, :permission_mode) || conversation.permission_mode
    space_id = value(attrs, :space_id) || conversation.space_id
    space_changed? = space_id != conversation.space_id

    with true <- mode in ["inherit", "restricted"] || {:error, :invalid_permission_mode},
         true <-
           Backend.Authz.can_conversation?(actor, :manage_resource_permissions, conversation) ||
             {:error, :forbidden},
         %Space{} = target_space <-
           Repo.get_by(Space, id: space_id, workspace_id: conversation.workspace_id),
         :ok <- authorize_target_space(actor, target_space, space_changed?) do
      before = serialize_resource_location(conversation)

      mutate(
        conversation.workspace_id,
        actor.id,
        "resource.permissions_updated",
        "resource",
        conversation.id,
        before,
        fn ->
          updated =
            conversation
            |> Conversation.system_changeset(%{
              space_id: space_id,
              permission_mode: mode
            })
            |> Repo.update!()

          Backend.Events.after_commit(fn ->
            Backend.Search.sync_channel_messages(updated.workspace_id, updated.id)
          end)

          updated
        end
      )
    else
      nil -> {:error, :invalid_space}
      error -> error
    end
  end

  def get_space!(workspace_id, id), do: Repo.get_by!(Space, workspace_id: workspace_id, id: id)
  def get_role!(workspace_id, id), do: Repo.get_by!(Role, workspace_id: workspace_id, id: id)
  def get_group!(workspace_id, id), do: Repo.get_by!(Group, workspace_id: workspace_id, id: id)

  def get_binding!(workspace_id, id),
    do: Repo.get_by!(RoleBinding, workspace_id: workspace_id, id: id)

  def get_membership!(workspace_id, id),
    do: Repo.get_by!(WorkspaceUser, workspace_id: workspace_id, id: id)

  def get_resource!(workspace_id, id) do
    Repo.get_by(Block, workspace_id: workspace_id, id: id) ||
      Repo.get_by!(Conversation, workspace_id: workspace_id, id: id, kind: "channel")
  end

  def serialize_space(space),
    do: %{id: space.id, name: space.name, kind: space.kind, ownerUserId: space.owner_user_id}

  def serialize_role(role) do
    %{
      id: role.id,
      name: role.name,
      description: role.description,
      capabilities: role.capability_mask |> Capabilities.names() |> Enum.map(&Atom.to_string/1),
      seedKey: role.seed_key
    }
  end

  def serialize_group(group) do
    members = if Ecto.assoc_loaded?(group.memberships), do: group.memberships, else: []

    %{
      id: group.id,
      name: group.name,
      description: group.description,
      memberIds: Enum.map(members, & &1.user_id)
    }
  end

  def serialize_binding(binding) do
    %{
      id: binding.id,
      principalType: binding.principal_type,
      principalId: binding.principal_id,
      roleId: binding.role_id,
      roleName: if(Ecto.assoc_loaded?(binding.role), do: binding.role.name, else: nil),
      scopeType: binding.scope_type,
      scopeId: binding.scope_id,
      appliesToChildren: binding.applies_to_children
    }
  end

  def serialize_membership(membership) do
    %{
      id: membership.id,
      userId: membership.id,
      name: membership.name,
      email: membership.email,
      accountType: membership.account_type,
      status: membership.status
    }
  end

  def serialize_membership_with_content(membership) do
    serialize_membership(membership)
    |> Map.put(:personalContent, personal_content_summary(membership))
  end

  def serialize_membership_with_content(membership, root_count) when is_integer(root_count) do
    serialize_membership(membership)
    |> Map.put(:personalContent, %{rootCount: root_count})
  end

  def serialize_resource(%Block{} = block), do: Backend.Blocks.serialize(block)

  def serialize_resource(%Conversation{} = conversation),
    do: Backend.Messages.serialize_conversation(conversation)

  defp seed_role!(workspace_id, key, name, description, mask) do
    %Role{workspace_id: workspace_id, seed_key: key}
    |> Role.changeset(%{name: name, description: description, capability_mask: mask})
    |> Repo.insert!()
  end

  # Runs `fun`, which changes the access the bindings decide, so clients catch up on it
  # (`Backend.PageSync.changing_access/4`). Workspace bindings don't grant content. Only the
  # bindings' principals can lose access, or `:losers` when given: a group's removed member,
  # `:none` for a change that only adds a grant. `:changed` are the users whose groups change
  # (`Backend.PageSync.note_access_change!/2`).
  defp changing_access(workspace_id, bindings, opts \\ [], fun) do
    changed = bindings

    bindings =
      for %{scope_type: type} = binding <- bindings, type in ["space", "resource"], do: binding

    result =
      Backend.PageSync.changing_access(
        workspace_id,
        for(
          %{scope_type: type, scope_id: id} <- bindings,
          do: {String.to_existing_atom(type), id}
        ),
        fun,
        Keyword.get_lazy(opts, :losers, fn -> principal_users(bindings) end)
      )

    # The bindings changed: those given, and the one added.
    binding_ids = for %RoleBinding{id: id} <- [result | changed], uniq: true, do: id

    Backend.PageSync.note_access_change!(
      workspace_id,
      Keyword.get(opts, :changed, []),
      Keyword.get(opts, :bindings, binding_ids)
    )

    result
  end

  # The users the bindings grant to, read before a change can remove them; `:all` for
  # bindings without a principal (a resource's own access) or for every member.
  defp principal_users(bindings) do
    Enum.reduce_while(bindings, MapSet.new(), fn binding, users ->
      case binding do
        %{principal_type: "user", principal_id: id} ->
          {:cont, MapSet.put(users, id)}

        %{principal_type: "group", principal_id: id} ->
          members =
            Repo.all(from m in GroupMembership, where: m.group_id == ^id, select: m.user_id)

          {:cont, MapSet.union(users, MapSet.new(members))}

        %{principal_type: "app"} ->
          {:cont, users}

        _ ->
          {:halt, :all}
      end
    end)
    |> case do
      :all -> :all
      users -> MapSet.to_list(users)
    end
  end

  defp group_bindings(group),
    do: where_binding(principal_type: "group", principal_id: group.id)

  defp where_binding(filters),
    do: Repo.all(from binding in RoleBinding, where: ^filters)

  defp mutate(workspace_id, actor_id, action, subject_type, subject_id, before, fun) do
    Events.transaction(fn ->
      result = fun.()
      after_state = serialize_subject(result)
      actual_subject_id = subject_id || Map.get(result, :id)

      Events.append!(workspace_id, action,
        actor_id: actor_id,
        subject_type: subject_type,
        subject_id: actual_subject_id,
        data: %{"before" => before, "after" => after_state}
      )

      result
    end)
  rescue
    error in Ecto.InvalidChangesetError -> {:error, error.changeset}
  end

  defp serialize_subject(%Space{} = value), do: serialize_space(value)
  defp serialize_subject(%Role{} = value), do: serialize_role(value)
  defp serialize_subject(%Group{} = value), do: serialize_group(value)

  defp serialize_subject(%RoleBinding{} = value),
    do: value |> Repo.preload(:role) |> serialize_binding()

  defp serialize_subject(%GroupMembership{} = value),
    do: %{groupId: value.group_id, userId: value.user_id}

  defp serialize_subject(%Block{} = value),
    do: serialize_resource_location(value)

  defp serialize_subject(%Conversation{} = value),
    do: serialize_resource_location(value)

  defp serialize_subject(%WorkspaceUser{} = value), do: serialize_membership(value)

  defp serialize_subject(_value), do: nil

  defp serialize_resource_location(value) do
    %{
      id: value.id,
      spaceId: value.space_id,
      permissionMode: value.permission_mode
    }
  end

  defp personal_space_roots(workspace_id, user_id) do
    case Repo.get_by(Space, workspace_id: workspace_id, kind: "personal", owner_user_id: user_id) do
      nil ->
        []

      space ->
        Repo.all(
          from block in Block, where: block.space_id == ^space.id and is_nil(block.parent_id)
        )
    end
  end

  defp clear_member_assignments!(workspace_id, user_id) do
    Repo.delete_all(
      from group_membership in GroupMembership,
        join: group in Group,
        on: group.id == group_membership.group_id,
        where: group.workspace_id == ^workspace_id and group_membership.user_id == ^user_id
    )

    Repo.delete_all(
      from binding in RoleBinding,
        where:
          binding.workspace_id == ^workspace_id and binding.principal_type == "user" and
            binding.principal_id == ^user_id
    )
  end

  defp authorize_target_space(_actor, _space, false), do: :ok

  defp authorize_target_space(actor, %Space{kind: "personal", owner_user_id: owner_id}, true) do
    if actor.id == owner_id, do: :ok, else: {:error, :forbidden}
  end

  defp authorize_target_space(actor, %Space{kind: "shared"} = space, true) do
    if Backend.Authz.can?(actor, :create_resource, space), do: :ok, else: {:error, :forbidden}
  end

  defp detach_from_parent!(%Block{parent_id: nil}, _actor_id), do: nil

  defp detach_from_parent!(block, actor_id) do
    if parent = Repo.get_by(Block, id: block.parent_id, workspace_id: block.workspace_id) do
      parent
      |> Block.system_changeset(%{
        children: Enum.reject(parent.children, &(&1 == block.id)),
        updated_by: actor_id
      })
      |> Repo.update!()
    end

    nil
  end

  defp sync_personal_sidebar!(block, actor, subtree) do
    subtree_ids = Enum.map(subtree, & &1.id)

    from(item in Backend.Sidebar.Item, where: item.page_block_id in ^subtree_ids)
    |> Repo.delete_all()

    case Repo.get(Space, block.space_id) do
      %Space{kind: "personal", owner_user_id: owner_id} when owner_id == actor.id ->
        Backend.Sidebar.add_page_to_private!(
          Repo.get!(Workspace, block.workspace_id),
          actor,
          block.id
        )

      _space ->
        :ok
    end

    :ok
  end

  defp capability_mask(attrs, fallback \\ nil) do
    case value(attrs, :capabilities) do
      nil when is_integer(fallback) -> {:ok, fallback}
      nil -> {:error, :capabilities_required}
      capabilities when is_list(capabilities) -> {:ok, Capabilities.mask(capabilities)}
      _ -> {:error, :invalid_capabilities}
    end
  rescue
    ArgumentError -> {:error, :invalid_capabilities}
  end

  defp authorize_workspace(actor, workspace, capability) do
    if Backend.Authz.can?(actor, capability, workspace), do: :ok, else: {:error, :forbidden}
  end

  defp authorize_space(actor, space, capability) do
    if Backend.Authz.can?(actor, capability, space), do: :ok, else: {:error, :forbidden}
  end

  defp authorize_binding_scope(actor, workspace, "workspace", scope_id) do
    if scope_id == workspace.id,
      do: authorize_workspace(actor, workspace, :manage_roles),
      else: {:error, :invalid_scope}
  end

  defp authorize_binding_scope(actor, _workspace, "space", scope_id) do
    case Repo.get(Space, scope_id) do
      nil -> {:error, :invalid_scope}
      space -> authorize_space(actor, space, :manage_space_roles)
    end
  end

  defp authorize_binding_scope(actor, workspace, "resource", scope_id) do
    case Repo.get_by(Block, id: scope_id, workspace_id: workspace.id) do
      nil ->
        case Repo.get_by(Conversation,
               id: scope_id,
               workspace_id: workspace.id,
               kind: "channel"
             ) do
          nil ->
            {:error, :invalid_scope}

          conversation ->
            if Backend.Authz.can_conversation?(actor, :share_resource, conversation) or
                 Backend.Authz.can_conversation?(
                   actor,
                   :manage_resource_permissions,
                   conversation
                 ),
               do: :ok,
               else: {:error, :forbidden}
        end

      block ->
        if Backend.Authz.can?(actor, :share_resource, block) or
             Backend.Authz.can?(actor, :manage_resource_permissions, block),
           do: :ok,
           else: {:error, :forbidden}
    end
  end

  defp validate_resource_share_mutation(_actor, _workspace, %{scope_type: scope_type}, _binding)
       when scope_type != "resource",
       do: :ok

  defp validate_resource_share_mutation(actor, workspace, attrs, binding) do
    resource = get_resource!(workspace.id, attrs.scope_id)

    if resource_permission_manager?(actor, resource) do
      :ok
    else
      created_by_actor? = is_nil(binding) or binding.created_by_id == actor.id

      if attrs.principal_type in ["user", "group"] and created_by_actor?,
        do: :ok,
        else: {:error, :forbidden}
    end
  end

  defp resource_permission_manager?(actor, %Block{} = block),
    do: Backend.Authz.can?(actor, :manage_resource_permissions, block)

  defp resource_permission_manager?(actor, %Conversation{} = conversation),
    do: Backend.Authz.can_conversation?(actor, :manage_resource_permissions, conversation)

  defp validate_binding_refs(workspace_id, attrs) do
    with true <-
           Repo.exists?(
             from role in Role,
               where: role.id == ^attrs.role_id and role.workspace_id == ^workspace_id
           ),
         true <- valid_principal?(workspace_id, attrs.principal_type, attrs.principal_id),
         true <- valid_scope?(workspace_id, attrs.scope_type, attrs.scope_id) do
      :ok
    else
      _ -> {:error, :invalid_binding}
    end
  end

  defp validate_binding_delegation(actor, workspace, attrs) do
    role = Repo.get_by!(Role, id: attrs.role_id, workspace_id: workspace.id)

    scope =
      case attrs.scope_type do
        "workspace" -> workspace
        "space" -> Repo.get_by!(Space, id: attrs.scope_id, workspace_id: workspace.id)
        "resource" -> get_resource!(workspace.id, attrs.scope_id)
      end

    validate_delegation(actor, scope, role.capability_mask)
  end

  defp validate_delegation(actor, %{workspace_id: workspace_id} = scope, requested_mask) do
    if Backend.Workspaces.owner?(actor.id, workspace_id) do
      :ok
    else
      actor_mask = Backend.Authz.effective_capability_mask(actor, scope)
      # Workspace capabilities in the role don't apply here, so they aren't handed out.
      requested_mask = requested_mask &&& bnot(Capabilities.mask(Capabilities.workspace()))

      if (actor_mask &&& requested_mask) == requested_mask,
        do: :ok,
        else: {:error, :delegation_denied}
    end
  end

  defp validate_delegation(actor, %Workspace{} = workspace, requested_mask) do
    if Backend.Workspaces.owner?(actor.id, workspace.id) do
      :ok
    else
      actor_mask = Backend.Authz.effective_capability_mask(actor, workspace)

      if (actor_mask &&& requested_mask) == requested_mask,
        do: :ok,
        else: {:error, :delegation_denied}
    end
  end

  defp valid_principal?(workspace_id, "workspace_members", id), do: id == workspace_id
  defp valid_principal?(workspace_id, "user", id), do: active_member?(workspace_id, id)

  defp valid_principal?(workspace_id, "group", id),
    do:
      Repo.exists?(
        from group in Group, where: group.id == ^id and group.workspace_id == ^workspace_id
      )

  defp valid_principal?(_workspace_id, "app", _id), do: false
  defp valid_principal?(_workspace_id, _type, _id), do: false

  defp valid_scope?(workspace_id, "workspace", id), do: id == workspace_id

  defp valid_scope?(workspace_id, "space", id),
    do:
      Repo.exists?(
        from space in Space, where: space.id == ^id and space.workspace_id == ^workspace_id
      )

  defp valid_scope?(workspace_id, "resource", id),
    do:
      Repo.exists?(
        from block in Block, where: block.id == ^id and block.workspace_id == ^workspace_id
      ) or
        Repo.exists?(
          from conversation in Conversation,
            where:
              conversation.id == ^id and conversation.workspace_id == ^workspace_id and
                conversation.kind == "channel"
        )

  defp valid_scope?(_workspace_id, _type, _id), do: false

  defp unused_space(space) do
    in_use =
      Repo.exists?(from block in Block, where: block.space_id == ^space.id) or
        Repo.exists?(from conversation in Conversation, where: conversation.space_id == ^space.id)

    if in_use, do: {:error, :space_in_use}, else: :ok
  end

  defp unused_role(role) do
    if Repo.exists?(from binding in RoleBinding, where: binding.role_id == ^role.id),
      do: {:error, :role_in_use},
      else: :ok
  end

  defp active_member?(workspace_id, user_id) do
    Repo.exists?(
      from membership in WorkspaceUser,
        where:
          membership.workspace_id == ^workspace_id and membership.id == ^user_id and
            membership.status == "active"
    )
  end

  defp ensure_active_member(workspace_id, user_id) do
    if active_member?(workspace_id, user_id), do: :ok, else: {:error, :not_a_workspace_member}
  end

  defp validate_account_type(account_type) when account_type in ["owner", "member", "guest"],
    do: :ok

  defp validate_account_type(_account_type), do: {:error, :invalid_account_type}

  defp validate_membership_status(status)
       when status in ["invited", "active", "suspended", "removed"],
       do: :ok

  defp validate_membership_status(_status), do: {:error, :invalid_membership_status}

  defp validate_initial_membership_status(status) when status in ["invited", "active"], do: :ok

  defp validate_initial_membership_status(_status),
    do: {:error, :invalid_membership_status}

  defp validate_membership_addition(nil, _status), do: :ok

  defp validate_membership_addition(%WorkspaceUser{}, _status),
    do: {:error, :already_a_workspace_member}

  defp validate_membership_transition(status, status), do: :ok

  defp validate_membership_transition("invited", status) when status in ["active", "removed"],
    do: :ok

  defp validate_membership_transition("active", status) when status in ["suspended", "removed"],
    do: :ok

  defp validate_membership_transition("suspended", status) when status in ["active", "removed"],
    do: :ok

  defp validate_membership_transition("removed", status) when status in ["invited", "active"],
    do: :ok

  defp validate_membership_transition(_from, _to),
    do: {:error, :invalid_membership_transition}

  defp preserve_owner_locked!(%WorkspaceUser{account_type: "owner"} = membership, new_type)
       when new_type != "owner" do
    owners =
      Repo.all(
        from candidate in WorkspaceUser,
          where:
            candidate.workspace_id == ^membership.workspace_id and candidate.status == "active" and
              candidate.account_type == "owner",
          lock: "FOR UPDATE"
      )

    if length(owners) <= 1, do: Repo.rollback(:last_workspace_owner)
    :ok
  end

  defp preserve_owner_locked!(_membership, _new_type), do: :ok

  defp normalize_keys(attrs) do
    attrs
    |> Enum.flat_map(fn
      {key, value} when is_atom(key) ->
        [{Map.get(@attribute_keys, Atom.to_string(key), key), value}]

      {key, value} ->
        if atom_key = @attribute_keys[key], do: [{atom_key, value}], else: []
    end)
    |> Map.new()
  end

  defp value(attrs, key), do: attrs |> normalize_keys() |> Map.get(key)
end
