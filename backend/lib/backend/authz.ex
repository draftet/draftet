defmodule Backend.Authz do
  import Bitwise
  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.Accounts.WorkspaceUser
  alias Backend.Messages.Conversation
  alias Backend.Permissions.{Capabilities, RoleBinding, Space}
  alias Backend.Repo
  alias Backend.Tasks.{TaskSource, TaskViewSource}
  alias Backend.Workspaces.Workspace

  @resource_types [:page, :table, :conversation, :agent, :app]
  @table_schema_commands ~w(
    createTableField updateTableField reorderTableField deleteTableField restoreTableField
    permanentlyDeleteTableField convertTableField createTableFieldOption updateTableFieldOption
    reorderTableFieldOption deleteTableFieldOption restoreTableFieldOption
  )
  @table_view_admin_commands ~w(
    setTableViewFieldVisibility reorderTableViewField createTaskSource
  )
  @row_cell_commands ~w(setTableCell addTableRelation removeTableRelation)
  @cache_key {__MODULE__, :evaluation_cache}
  @kept_key {__MODULE__, :kept_answers}
  # Pages nest no deeper than this, also if their parents loop.
  @max_page_depth 64

  def with_cache(fun) when is_function(fun, 0) do
    case Process.get(@cache_key) do
      nil ->
        Process.put(@cache_key, %{})

        try do
          fun.()
        after
          Process.delete(@cache_key)
        end

      _cache ->
        fun.()
    end
  end

  @doc "Runs `fun` with a cache of its own: answers from before a change don't carry over."
  def with_fresh_cache(fun) when is_function(fun, 0) do
    previous = Process.get(@cache_key)
    Process.put(@cache_key, %{})

    try do
      fun.()
    after
      if previous, do: Process.put(@cache_key, previous), else: Process.delete(@cache_key)
    end
  end

  # As `with_fresh_cache/1`, but what the workspace's version counts the changes of (`counted?/2`)
  # is answered from the cache around it, and kept there.
  defp with_counted_answers(fun) do
    around = Process.get(@cache_key) || %{}
    previous = Process.put(@kept_key, around)

    try do
      {result, answers} = with_shared_cache(%{}, fun)
      counted = Map.filter(answers, fn {key, value} -> counted?(key, value) end)
      if Process.get(@cache_key), do: Process.put(@cache_key, Map.merge(around, counted))
      result
    after
      if previous, do: Process.put(@kept_key, previous), else: Process.delete(@kept_key)
    end
  end

  # Every change to these advances the workspace's version (`Backend.Functions.Cache`). Not so for
  # rows and their pages, nor for a block that doesn't exist yet.
  defp counted?({:membership, _user_id, _workspace_id}, _value), do: true
  defp counted?({:principal_bindings, _user_id, _workspace_id, _account_type}, _value), do: true
  defp counted?({:space, _space_id}, _value), do: true
  defp counted?({:own_app, _app_block_id, _user_id}, _value), do: true
  defp counted?({:block, _workspace_id, _block_id}, %Block{table_row: false}), do: true
  defp counted?(_key, _value), do: false

  @doc """
  Runs `fun` with the answers in `cache`, and returns the ones about users themselves
  (memberships and their bindings) with what `fun` looked up added. They only change with an
  authorization event (`Backend.Events.authorization_event?/1`); a holder drops them then.
  """
  def with_user_cache(cache, fun) when is_map(cache) and is_function(fun, 0) do
    previous = Process.get(@cache_key)
    Process.put(@cache_key, cache)

    try do
      result = fun.()
      {result, Map.filter(Process.get(@cache_key), fn {key, _} -> user_scoped?(key) end)}
    after
      if previous, do: Process.put(@cache_key, previous), else: Process.delete(@cache_key)
    end
  end

  @doc """
  Runs `fun` with the answers in `cache`, and returns all of them, with what `fun` looked up
  added: `{result, cache}` (`Backend.Functions.Cache`).
  """
  def with_shared_cache(cache, fun) when is_map(cache) and is_function(fun, 0) do
    previous = Process.put(@cache_key, cache)

    try do
      result = fun.()
      {result, Process.get(@cache_key) || %{}}
    after
      if previous, do: Process.put(@cache_key, previous), else: Process.delete(@cache_key)
    end
  end

  @doc """
  Within `with_cache/1`, looks up what checking the access of each of `user_ids` needs about
  them (`user_caches/2`) in one query, so checking many users doesn't query once for each.
  """
  def preload_users(user_ids, workspace_id) do
    with %{} = cache <- Process.get(@cache_key) do
      missing = Enum.reject(user_ids, &Map.has_key?(cache, {:membership, &1, workspace_id}))

      if missing != [] do
        answers = user_ids_answers(missing, workspace_id)
        Process.put(@cache_key, Map.merge(Process.get(@cache_key), answers))
      end
    end

    :ok
  end

  defp user_ids_answers(user_ids, workspace_id),
    do: user_ids |> user_caches(workspace_id) |> Map.values() |> Enum.reduce(%{}, &Map.merge/2)

  @doc """
  The answers about each of `user_ids` (`with_user_cache/2`), however many users: what checking
  their access needs besides the resources. Uses indexed lookups for active members, their
  group memberships, and one joined query for all applicable bindings and roles.
  """
  def user_caches(user_ids, workspace_id) do
    user_ids = Enum.uniq(user_ids)

    if user_ids == [] do
      %{}
    else
      members =
        Repo.all(
          from member in WorkspaceUser,
            where:
              member.id in ^user_ids and member.workspace_id == ^workspace_id and
                member.status == "active"
        )

      active_ids = Enum.map(members, & &1.id)

      groups_by_user =
        if active_ids == [] do
          %{}
        else
          Repo.all(
            from gm in Backend.Permissions.GroupMembership,
              where: gm.workspace_id == ^workspace_id and gm.user_id in ^active_ids,
              select: {gm.user_id, gm.group_id}
          )
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        end

      all_group_ids =
        groups_by_user
        |> Map.values()
        |> List.flatten()
        |> Enum.uniq()

      has_workspace_member? = Enum.any?(members, &(&1.account_type in ["owner", "member"]))

      all_bindings =
        if active_ids == [] do
          []
        else
          user_cond =
            dynamic([b], b.principal_type == "user" and b.principal_id in ^active_ids)

          cond_expr =
            if all_group_ids != [] do
              dynamic(
                [b],
                ^user_cond or (b.principal_type == "group" and b.principal_id in ^all_group_ids)
              )
            else
              user_cond
            end

          cond_expr =
            if has_workspace_member? do
              dynamic(
                [b],
                ^cond_expr or
                  (b.principal_type == "workspace_members" and b.principal_id == ^workspace_id)
              )
            else
              cond_expr
            end

          Repo.all(
            from b in RoleBinding,
              join: r in assoc(b, :role),
              where: b.workspace_id == ^workspace_id,
              where: ^cond_expr,
              preload: [role: r]
          )
        end

      by_type = Enum.group_by(all_bindings, & &1.principal_type)
      user_bindings_by_id = Enum.group_by(Map.get(by_type, "user", []), & &1.principal_id)
      group_bindings_by_id = Enum.group_by(Map.get(by_type, "group", []), & &1.principal_id)
      workspace_bindings = Map.get(by_type, "workspace_members", [])

      found =
        Map.new(members, fn member ->
          direct = Map.get(user_bindings_by_id, member.id, [])

          from_groups =
            groups_by_user
            |> Map.get(member.id, [])
            |> Enum.flat_map(&Map.get(group_bindings_by_id, &1, []))

          from_workspace =
            if member.account_type in ["owner", "member"], do: workspace_bindings, else: []

          {member.id,
           %{
             {:membership, member.id, workspace_id} => member,
             {:principal_bindings, member.id, workspace_id, member.account_type} =>
               direct ++ from_groups ++ from_workspace
           }}
        end)

      Map.new(user_ids, fn user_id ->
        {user_id, Map.get(found, user_id, %{{:membership, user_id, workspace_id} => nil})}
      end)
    end
  end

  @doc """
  The workspace's bindings with their roles, kept in a table of the calling process by scope:
  what reaches a block or a conversation (`block_bindings/2`, `conversation_bindings/2`). A
  workspace has far fewer bindings than users, so many users are loaded as who they are
  (`user_principals/2`) and answered from these (`Backend.Authz.Classes`). The table keeps them off the process's
  heap, where a large, long-lived set would make every collection slow; a lookup copies only
  what it finds. `drop_index/1` deletes it.
  """
  def binding_index(workspace_id) do
    index = %{table: :ets.new(:binding_index, [:set, :protected])}
    load_bindings(index, workspace_id)
  end

  def drop_index(%{table: table}), do: :ets.delete(table)

  @doc "Reads the workspace's bindings into `index` again (`binding_index/1`)."
  def load_bindings(%{table: table} = index, workspace_id) do
    roles = workspace_roles(workspace_id)

    bindings =
      from(binding in RoleBinding, where: binding.workspace_id == ^workspace_id)
      |> Repo.all()
      |> Enum.map(&slim_binding(&1, roles))

    :ets.delete_all_objects(table)

    :ets.insert(
      table,
      Enum.concat([
        for(binding <- bindings, do: {{:id, binding.id}, binding}),
        for(
          {key, list} <- Enum.group_by(bindings, &{&1.scope_type, &1.scope_id}),
          do: {{:scope, key}, list}
        )
      ])
    )

    index
  end

  @doc """
  `index` (`binding_index/1`) with the bindings `binding_ids` read again: changed, added or
  deleted. Roles are read again too, their masks may be what changed.
  """
  def reindex_bindings(%{table: table} = index, binding_ids, workspace_id) do
    roles = workspace_roles(workspace_id)

    for id <- binding_ids, [{_, binding}] <- [:ets.take(table, {:id, id})] do
      update_list(
        table,
        {:scope, {binding.scope_type, binding.scope_id}},
        &Enum.reject(&1, fn b -> b.id == id end)
      )
    end

    for binding <-
          Repo.all(
            from binding in RoleBinding,
              where: binding.workspace_id == ^workspace_id and binding.id in ^binding_ids
          ),
        binding = slim_binding(binding, roles) do
      :ets.insert(table, {{:id, binding.id}, binding})

      update_list(table, {:scope, {binding.scope_type, binding.scope_id}}, &[binding | &1])
    end

    index
  end

  @doc "The bindings on a scope `{type, id}` (`:scope`)."
  def index_bindings(%{table: table}, kind, key) do
    case :ets.lookup(table, {kind, key}) do
      [{_key, bindings}] -> bindings
      [] -> []
    end
  end

  defp update_list(table, key, fun) do
    case fun.(Enum.flat_map(:ets.lookup(table, key), &elem(&1, 1))) do
      [] -> :ets.delete(table, key)
      list -> :ets.insert(table, {key, list})
    end
  end

  # What checking reads of a binding, without what loading it brought.
  defp slim_binding(binding, roles) do
    role = roles[binding.role_id]

    %{
      id: binding.id,
      principal_type: binding.principal_type,
      principal_id: binding.principal_id,
      scope_type: binding.scope_type,
      scope_id: binding.scope_id,
      applies_to_children: binding.applies_to_children,
      role_id: binding.role_id,
      role: %{id: role.id, name: role.name, capability_mask: role.capability_mask}
    }
  end

  defp workspace_roles(workspace_id),
    do:
      Repo.all(from role in Backend.Permissions.Role, where: role.workspace_id == ^workspace_id)
      |> Map.new(&{&1.id, &1})

  @doc """
  Who `user_ids` are, besides their bindings: `%{user_id => %{member, groups}}`, the active
  membership (`nil` for none) and the ids of their groups. Two queries, however many users.
  """
  def user_principals(user_ids, workspace_id) do
    user_ids = Enum.uniq(user_ids)

    members =
      Repo.all(
        from member in WorkspaceUser,
          where:
            member.id in ^user_ids and member.workspace_id == ^workspace_id and
              member.status == "active"
      )
      |> Map.new(&{&1.id, &1})

    groups =
      Repo.all(
        from membership in Backend.Permissions.GroupMembership,
          where: membership.workspace_id == ^workspace_id and membership.user_id in ^user_ids,
          select: {membership.user_id, membership.group_id}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.new(user_ids, fn user_id ->
      {user_id, %{member: Map.get(members, user_id), groups: Map.get(groups, user_id, [])}}
    end)
  end

  @doc """
  The bindings that can reach `block`, for any principal: on it or a page above it that it
  inherits from, and on its Space unless a page between restricts it. A user's capabilities on
  it follow from their account type and which of these are theirs, besides the exceptions
  `Backend.Authz.Classes` names. Run with the block's resources cached.
  """
  def block_bindings(%Block{} = block, index) do
    resource = authorization_resource(block)
    resources = resource_ancestors(resource)
    boundary = Enum.find_index(resources, &(&1.permission_mode == "restricted"))

    inherited =
      case boundary do
        nil -> resources
        index -> Enum.take(resources, index + 1)
      end

    ids = MapSet.new(inherited, & &1.id)

    on_resources =
      for ancestor <- inherited,
          binding <- index_bindings(index, :scope, {"resource", ancestor.id}),
          resource_binding?(binding, resource.id, ids),
          do: binding

    if boundary,
      do: on_resources,
      else: on_resources ++ index_bindings(index, :scope, {"space", resource.space_id})
  end

  @doc """
  If `block` sits strictly inside an `app` page without a `restricted` boundary between them
  (e.g. the app's owned database and its tables/rows), returns `{app, below_app_ids}` where
  `below_app_ids` are the resource ids from `block` up to (not including) `app`.
  Capabilities only inherit across the `app -> child` boundary for users with `:edit_content`
  on the app, so sharing an app as `Viewer` never leaks its owned tables.
  """
  def app_ancestor(%Block{} = block) do
    block |> authorization_resource() |> resource_ancestors() |> app_ancestor_of()
  end

  defp app_ancestor_of(resources) do
    boundary = Enum.find_index(resources, &(&1.permission_mode == "restricted"))

    inherited =
      case boundary do
        nil -> resources
        index -> Enum.take(resources, index + 1)
      end

    case inherited do
      [_self | rest] ->
        case Enum.split_while(rest, &(&1.type != :app)) do
          {between, [%Block{type: :app} = app | _]} ->
            below = [hd(inherited) | between]
            {app, MapSet.new(below, & &1.id)}

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  @doc "`fun`'s answer, kept in the evaluation cache under `key` while there is one."
  def memo(key, fun), do: cached(key, fun)

  @doc """
  What decides access to `conversation`: `{:block, block}` for a page's chat, `{:conversation,
  target}` for a channel of its own (a thread's is its channel's), `:deleted` when its page is.
  Run with its resources cached (`conversation_resources/1`).
  """
  def conversation_scope(%Conversation{} = conversation) do
    target = authorization_conversation(conversation)

    case cached_block(target.workspace_id, target.id) do
      %Block{alive: false} -> :deleted
      %Block{} = block -> {:block, block}
      nil -> {:conversation, target}
    end
  end

  @doc """
  As `block_bindings/2` for a channel of its own (`conversation_scope/1`): those on it, and on
  its Space unless it restricts access.
  """
  def conversation_bindings(%Conversation{} = target, index) do
    on_conversation = index_bindings(index, :scope, {"resource", target.id})

    if target.permission_mode == "inherit",
      do: on_conversation ++ index_bindings(index, :scope, {"space", target.space_id}),
      else: on_conversation
  end

  @doc "As `personal_owner/1`, for a channel of its own."
  def space_owner(space_id) do
    case cached_space(space_id) do
      %Space{kind: "personal", owner_user_id: owner_id} -> owner_id
      _space -> nil
    end
  end

  @doc """
  The user whose personal Space `block` is in, who has capabilities there their class doesn't;
  `nil` in other Spaces. Run with the block's resources cached (`block_resources/1`).
  """
  def personal_owner(%Block{} = block), do: space_owner(authorization_resource(block).space_id)

  defp user_scoped?({:membership, _user_id, _workspace_id}), do: true
  defp user_scoped?({:principal_bindings, _user_id, _workspace_id, _account_type}), do: true
  defp user_scoped?(_key), do: false

  def can?(nil, _capability, _scope), do: false
  def can?(user, :read, scope), do: can?(user, :view, scope)
  def can?(user, :write, scope), do: can?(user, :edit_content, scope)

  def can?(user, capability, %Workspace{} = workspace) do
    case membership(user.id, workspace.id) do
      nil ->
        false

      _membership when capability == :view ->
        true

      membership ->
        Capabilities.includes?(workspace_capabilities(user, membership, workspace.id), capability)
    end
  end

  def can?(user, capability, %Space{} = space) do
    case membership(user.id, space.workspace_id) do
      nil ->
        false

      membership ->
        Capabilities.includes?(space_capabilities(user, membership, space), capability)
    end
  end

  def can?(user, capability, %Block{} = block) do
    case membership(user.id, block.workspace_id) do
      nil ->
        false

      membership ->
        Capabilities.includes?(resource_capabilities(user, membership, block), capability)
    end
  end

  def effective_capability_mask(nil, _scope), do: 0

  def effective_capability_mask(user, %Workspace{} = workspace) do
    case membership(user.id, workspace.id) do
      nil -> 0
      membership -> workspace_capabilities(user, membership, workspace.id)
    end
  end

  def effective_capability_mask(user, %Space{} = space) do
    case membership(user.id, space.workspace_id) do
      nil -> 0
      membership -> space_capabilities(user, membership, space)
    end
  end

  def effective_capability_mask(user, %Block{} = block) do
    case membership(user.id, block.workspace_id) do
      nil ->
        0

      membership ->
        resource_capabilities(user, membership, block)
    end
  end

  def effective_capability_mask(user, %Conversation{} = conversation) do
    target = authorization_conversation(conversation)

    case cached_block(target.workspace_id, target.id) do
      %Block{} = block ->
        effective_capability_mask(user, block)

      nil ->
        case membership(user.id, target.workspace_id) do
          nil -> 0
          membership -> standalone_conversation_capabilities(user, membership, target) |> elem(0)
        end
    end
  end

  def access_snapshot(user, %Workspace{} = workspace, opts \\ []) do
    spaces = Keyword.get(opts, :spaces, []) |> Enum.uniq_by(& &1.id)
    resources = Keyword.get(opts, :resources, []) |> Enum.uniq_by(& &1.id)
    resource_masks = Keyword.get(opts, :resource_masks, %{})

    with_cache(fn ->
      preload_spaces(spaces)
      preload_blocks(Enum.filter(resources, &match?(%Block{}, &1)))

      %{
        capabilitySchema: 1,
        workspace: encode_mask(effective_capability_mask(user, workspace)),
        spaces:
          Map.new(spaces, fn space ->
            {space.id, encode_mask(effective_capability_mask(user, space))}
          end),
        resources:
          Map.new(resources, fn resource ->
            mask =
              Map.get_lazy(resource_masks, resource.id, fn ->
                effective_capability_mask(user, resource)
              end)

            {resource.id, encode_mask(mask)}
          end)
      }
    end)
  end

  def encode_mask(mask) when is_integer(mask) and mask >= 0,
    do: "0x" <> String.upcase(Integer.to_string(mask, 16))

  def can_conversation?(user, capability, %Conversation{} = conversation) do
    target = authorization_conversation(conversation)

    case cached_block(target.workspace_id, target.id) do
      %Block{alive: false} -> false
      %Block{} = block -> can?(user, capability, block)
      nil -> can_standalone_conversation?(user, capability, target)
    end
  end

  @doc """
  The conversation with what checking access to it reads besides the user, in one query: a
  thread's channel, the conversation's page with the pages above it, and their Spaces, cached
  for the checks that follow.
  """
  def load_conversation(conversation_id) do
    # The conversation's page and every block above it, walking up `parent_id`.
    first =
      from conversation in Conversation,
        where: conversation.id == ^conversation_id,
        left_join: parent in Conversation,
        on:
          conversation.kind == "message_thread" and
            parent.id == conversation.parent_conversation_id,
        join: block in Block,
        on:
          block.id == coalesce(parent.id, conversation.id) and
            block.workspace_id == conversation.workspace_id,
        select: %{
          id: block.id,
          parent_id: block.parent_id,
          workspace_id: block.workspace_id,
          depth: 0
        }

    above =
      from block in Block,
        join: chain in "conversation_chain",
        on: block.id == chain.parent_id and block.workspace_id == chain.workspace_id,
        where: chain.depth < @max_page_depth,
        select: %{
          id: block.id,
          parent_id: block.parent_id,
          workspace_id: block.workspace_id,
          depth: chain.depth + 1
        }

    query =
      from(conversation in Conversation,
        where: conversation.id == ^conversation_id,
        left_join: parent in Conversation,
        on:
          conversation.kind == "message_thread" and
            parent.id == conversation.parent_conversation_id,
        left_join: chain in "conversation_chain",
        on: true,
        left_join: block in Block,
        on: block.id == chain.id,
        left_join: space in Space,
        on:
          space.id ==
            coalesce(block.space_id, coalesce(parent.space_id, conversation.space_id)),
        select: {conversation, parent, block, space}
      )
      |> recursive_ctes(true)
      |> with_cte("conversation_chain", as: ^union_all(first, ^above))

    case Repo.all(query) do
      [] ->
        nil

      [{conversation, parent, _, _} | _] = rows ->
        target = parent || conversation

        # A standalone conversation has no page: cached as such.
        answers =
          Enum.reduce(
            rows,
            %{{:block, target.workspace_id, target.id} => nil},
            fn {_, _, block, space}, answers ->
              answers
              |> then(
                &if(block,
                  do: Map.put(&1, {:block, block.workspace_id, block.id}, block),
                  else: &1
                )
              )
              |> then(&if(space, do: Map.put(&1, {:space, space.id}, space), else: &1))
            end
          )
          |> then(&if(parent, do: Map.put(&1, {:conversation, parent.id}, parent), else: &1))

        case Process.get(@cache_key) do
          nil -> :ok
          cache -> Process.put(@cache_key, Map.merge(cache, answers))
        end

        conversation
    end
  end

  @doc """
  The conversation, and what deciding access to it reads that is the same for every user: its
  page and the pages above it, its Space, in one query (`load_conversation/1`). Answers for
  many users at once start from it (`with_user_cache/2`), so each needs only what is about the
  user. `{nil, %{}}` when it doesn't exist.
  """
  def conversation_resources(conversation_id) do
    with_fresh_cache(fn ->
      case load_conversation(conversation_id) do
        nil -> {nil, %{}}
        conversation -> {conversation, Process.get(@cache_key)}
      end
    end)
  end

  @doc "As `conversation_resources/1`, for blocks: themselves, their pages and those above, Spaces."
  def block_resources(blocks) do
    with_fresh_cache(fn ->
      preload_blocks(blocks)

      for block <- blocks do
        resource = authorization_resource(block)
        resource_ancestors(resource)
        cached_space(resource.space_id)
      end

      Process.get(@cache_key)
    end)
  end

  @doc """
  Within `with_cache/1`, batch-loads `blocks`, all missing ancestor blocks along `parent_id`
  (via a single recursive CTE per workspace), and all distinct Spaces in one query, eliminating
  N+1 queries during bulk authorization checks.
  """
  def preload_blocks([]), do: :ok

  def preload_blocks(blocks) do
    with %{} = cache <- Process.get(@cache_key) do
      cache =
        Enum.reduce(blocks, cache, fn block, acc ->
          Map.put(acc, {:block, block.workspace_id, block.id}, block)
        end)

      # Fetch missing ancestors in one recursive CTE per workspace.
      cache =
        blocks
        |> Enum.group_by(& &1.workspace_id)
        |> Enum.reduce(cache, fn {workspace_id, ws_blocks}, acc ->
          missing_parent_ids =
            ws_blocks
            |> Enum.map(& &1.parent_id)
            |> Enum.filter(&(is_binary(&1) and not Map.has_key?(acc, {:block, workspace_id, &1})))
            |> Enum.uniq()

          if missing_parent_ids == [] do
            acc
          else
            ancestors = load_ancestor_blocks(workspace_id, missing_parent_ids)

            Enum.reduce(ancestors, acc, fn ancestor, inner ->
              Map.put(inner, {:block, ancestor.workspace_id, ancestor.id}, ancestor)
            end)
          end
        end)

      # Fetch all distinct uncached Spaces in one query.
      space_ids =
        cache
        |> Enum.flat_map(fn
          {{:block, _ws, _id}, %Block{space_id: space_id}} when is_binary(space_id) ->
            if Map.has_key?(cache, {:space, space_id}), do: [], else: [space_id]

          _ ->
            []
        end)
        |> Enum.uniq()

      cache =
        if space_ids == [] do
          cache
        else
          spaces = Repo.all(from s in Space, where: s.id in ^space_ids)
          Enum.reduce(spaces, cache, fn s, acc -> Map.put(acc, {:space, s.id}, s) end)
        end

      Process.put(@cache_key, cache)
    end

    :ok
  end

  @doc false
  def preload_blocks_map(blocks) do
    preload_blocks(blocks)

    case Process.get(@cache_key) do
      %{} = cache ->
        for {{:block, _ws_id, id}, %Block{} = block} <- cache, into: %{}, do: {id, block}

      _ ->
        Map.new(blocks, &{&1.id, &1})
    end
  end

  defp preload_spaces([]), do: :ok

  defp preload_spaces(spaces) do
    with %{} = cache <- Process.get(@cache_key) do
      cache = Enum.reduce(spaces, cache, fn s, acc -> Map.put(acc, {:space, s.id}, s) end)
      Process.put(@cache_key, cache)
    end

    :ok
  end

  defp load_ancestor_blocks(workspace_id, parent_ids) do
    seed =
      from b in Block,
        where: b.workspace_id == ^workspace_id and b.id in ^parent_ids,
        select: %{id: b.id, parent_id: b.parent_id, workspace_id: b.workspace_id, depth: 0}

    step =
      from b in Block,
        join: c in "ancestor_chain",
        on: b.id == c.parent_id and b.workspace_id == c.workspace_id,
        where: c.depth < @max_page_depth,
        select: %{
          id: b.id,
          parent_id: b.parent_id,
          workspace_id: b.workspace_id,
          depth: c.depth + 1
        }

    from(b in Block,
      join: c in "ancestor_chain",
      on: b.id == c.id and b.workspace_id == c.workspace_id,
      distinct: b.id
    )
    |> recursive_ctes(true)
    |> with_cte("ancestor_chain", as: ^union_all(seed, ^step))
    |> Repo.all()
  end

  @doc """
  What deciding who can see `scope` reads besides the users, run with its resources cached.
  An answer stays right while this is equal, so `{true, key}` can be kept until an
  authorization event.
  """
  def access_key(%Block{} = block) do
    resource = authorization_resource(block)
    resources = resource_ancestors(resource)

    {true,
     [access_view(block), access_view(resource), access_view(cached_space(resource.space_id))] ++
       Enum.map(resources, &access_view/1)}
  end

  def access_key(%Conversation{} = conversation) do
    target = authorization_conversation(conversation)

    case cached_block(target.workspace_id, target.id) do
      %Block{alive: false} ->
        {true, :deleted}

      %Block{} = block ->
        access_key(block)

      nil ->
        {true,
         [
           Map.take(target, [:id, :workspace_id, :space_id, :permission_mode]),
           access_view(cached_space(target.space_id))
         ]}
    end
  end

  defp access_view(%Block{} = block),
    do:
      Map.take(block, [
        :id,
        :workspace_id,
        :type,
        :parent_id,
        :space_id,
        :permission_mode,
        :alive,
        :table_row
      ])

  defp access_view(%Space{} = space),
    do: Map.take(space, [:id, :workspace_id, :kind, :owner_user_id])

  def explain(user, capability, %Block{} = block) do
    resource = authorization_resource(block)
    membership = membership(user.id, resource.workspace_id)

    if membership do
      {mask, bindings} = resource_capabilities_with_bindings(user, membership, resource)

      %{
        allowed: Capabilities.includes?(mask, capability),
        capability: Atom.to_string(capability),
        effectiveCapabilities: mask |> Capabilities.names() |> Enum.map(&Atom.to_string/1),
        bindings:
          Enum.map(bindings, fn binding ->
            %{
              id: binding.id,
              roleId: binding.role_id,
              roleName: binding.role.name,
              principalType: binding.principal_type,
              principalId: binding.principal_id,
              scopeType: binding.scope_type,
              scopeId: binding.scope_id
            }
          end)
      }
    else
      %{
        allowed: false,
        capability: Atom.to_string(capability),
        effectiveCapabilities: [],
        bindings: []
      }
    end
  end

  def explain(user, capability, %Conversation{} = conversation) do
    target = authorization_conversation(conversation)

    case cached_block(target.workspace_id, target.id) do
      %Block{} = block ->
        explain(user, capability, block)

      nil ->
        case membership(user.id, target.workspace_id) do
          nil ->
            %{
              allowed: false,
              capability: Atom.to_string(capability),
              effectiveCapabilities: [],
              bindings: []
            }

          membership ->
            {mask, bindings} = standalone_conversation_capabilities(user, membership, target)

            %{
              allowed: Capabilities.includes?(mask, capability),
              capability: Atom.to_string(capability),
              effectiveCapabilities: mask |> Capabilities.names() |> Enum.map(&Atom.to_string/1),
              bindings: Enum.map(bindings, &serialize_explanation_binding/1)
            }
        end
    end
  end

  def authorization_resource(%Block{} = block) do
    cached({:authorization_resource, block.id}, fn ->
      do_authorization_resource(block, MapSet.new())
    end)
  end

  def filter_viewable_blocks(blocks, user) do
    with_cache(fn -> Enum.filter(blocks, &can?(user, :view, &1)) end)
  end

  def authorize_transactions(user, %Workspace{} = workspace, payload) do
    payload = Backend.Operations.normalize_payload(payload)
    # One check of a transaction looks each user, block and binding up once.
    with_cache(fn -> do_authorize_transactions(user, workspace, payload) end)
  end

  @doc """
  Authorizes a single transaction against the current database state with a fresh cache.
  Called by `Backend.Operations.submit/3` inside the write transaction after verifying the
  transaction hasn't already been applied.

  With `reuse_access: true`, who may do what is answered from the cache around it. Only for an
  app's function: its commit holds the workspace's version (`Backend.Functions.Cache.hold/1`),
  and fails if any of that changed.
  """
  def authorize_transaction(user, %Workspace{} = workspace, transaction, opts \\ []) do
    transaction = Backend.Operations.normalize_transaction(transaction)
    run = if opts[:reuse_access], do: &with_counted_answers/1, else: &with_fresh_cache/1

    run.(fn ->
      if can?(user, :view, workspace) do
        do_authorize_transaction(user, workspace, transaction)
      else
        forbidden("workspace", workspace.id, :view)
      end
    end)
  end

  @doc """
  Captures lightweight pre-apply state for blocks that could be detached to a Space root or
  expose an `app_embed` during `transaction`, used by `verify_post_apply/4`.
  """
  def snapshot_for_transaction(workspace_id, transaction) do
    operations = Map.get(transaction, "operations", [])
    detach_ids = post_apply_detach_candidate_ids(operations)
    embed_root_ids = post_apply_embed_candidate_ids(operations)
    children_ids = post_apply_children_candidate_ids(operations)

    created_app_ids =
      for %{"command" => "set", "args" => %{"type" => "app", "id" => id}} <- operations,
          uuid = normalize_uuid(id),
          uuid != nil,
          into: MapSet.new(),
          do: uuid

    created_app_ids =
      if MapSet.size(created_app_ids) == 0 do
        created_app_ids
      else
        existing_app_ids = existing_entity_ids(MapSet.to_list(created_app_ids))
        MapSet.difference(created_app_ids, existing_app_ids)
      end

    before_alive_roots =
      if detach_ids == [] do
        MapSet.new()
      else
        from(b in Block,
          where:
            b.workspace_id == ^workspace_id and b.id in ^detach_ids and b.alive == true and
              is_nil(b.parent_id),
          select: b.id
        )
        |> Repo.all()
        |> MapSet.new()
      end

    before_embeds =
      if embed_root_ids == [] do
        %{}
      else
        with_fresh_cache(fn -> snapshot_embed_states(workspace_id, embed_root_ids) end)
      end

    before_children =
      if children_ids == [] do
        %{}
      else
        from(b in Block,
          where: b.workspace_id == ^workspace_id and b.id in ^children_ids,
          select: {b.id, b.children}
        )
        |> Repo.all()
        |> Map.new(fn {id, children} -> {id, MapSet.new(children || [])} end)
      end

    %{
      detach_ids: detach_ids,
      embed_root_ids: embed_root_ids,
      children_ids: children_ids,
      before_alive_roots: before_alive_roots,
      before_embeds: before_embeds,
      before_children: before_children,
      created_app_ids: created_app_ids
    }
  end

  @doc """
  Verifies post-apply invariants against the real in-transaction database state after
  `apply_operations!/4`:
    * Any block that became an alive Space-root block requires `:create_resource` on its Space.
    * Any `app_embed` that became effectively alive, changed `appId`, or changed host resource
      (including via moving or restoring a non-resource container) requires `:share_resource`
      on its target app.
    * Any ID newly added to a block's `children` array via `set` or `update` must actually have
      that block as its `parent_id` (or its branch source page's `id` for branch pages).
  """
  def verify_post_apply(user, %Workspace{} = workspace, before_state, _transaction) do
    if before_state.detach_ids == [] and before_state.embed_root_ids == [] and
         before_state.children_ids == [] do
      :ok
    else
      with_fresh_cache(fn ->
        with :ok <- verify_post_apply_detaches(user, workspace.id, before_state),
             :ok <- verify_post_apply_embeds(user, workspace.id, before_state) do
          verify_post_apply_children(workspace.id, before_state)
        end
      end)
    end
  end

  defp post_apply_children_candidate_ids(operations) do
    operations
    |> Enum.flat_map(fn
      %{"command" => "set", "args" => %{"id" => id, "children" => children}}
      when is_list(children) and children != [] ->
        [id]

      %{"command" => "update", "pointer" => %{"id" => id}, "args" => args}
      when is_map(args) ->
        if Map.has_key?(args, "children"), do: [id], else: []

      _ ->
        []
    end)
    |> Enum.map(&normalize_uuid/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp verify_post_apply_children(_workspace_id, %{children_ids: []}), do: :ok

  defp verify_post_apply_children(workspace_id, %{
         children_ids: children_ids,
         before_children: before_children
       }) do
    blocks =
      from(b in Block,
        where: b.workspace_id == ^workspace_id and b.id in ^children_ids,
        select: {b.id, b.children}
      )
      |> Repo.all()

    added_by_parent =
      for {parent_id, after_children} <- blocks,
          prev = Map.get(before_children, parent_id, MapSet.new()),
          added = Enum.reject(after_children || [], &MapSet.member?(prev, &1)),
          added != [],
          do: {parent_id, added}

    if added_by_parent == [] do
      :ok
    else
      all_added_ids = added_by_parent |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq()

      case Enum.find(all_added_ids, &(not is_binary(&1) or Ecto.UUID.cast(&1) == :error)) do
        nil ->
          parent_ids = Enum.map(added_by_parent, &elem(&1, 0))

          # Branch pages and copied containers inside branches legitimately list their source
          # page/container's child pages in `children`.
          parent_blocks =
            from(b in Block,
              where: b.workspace_id == ^workspace_id and b.id in ^parent_ids
            )
            |> Repo.all()

          preload_blocks(parent_blocks)

          parent_enclosing_page =
            Map.new(parent_blocks, fn block ->
              {block.id, authorization_resource(block).id}
            end)

          enclosing_page_ids = parent_enclosing_page |> Map.values() |> Enum.uniq()

          branches_by_page =
            if enclosing_page_ids == [] do
              %{}
            else
              from(br in Backend.Branches.Branch,
                where:
                  br.workspace_id == ^workspace_id and br.branch_page_id in ^enclosing_page_ids,
                select: {br.branch_page_id, br.page_id, br.block_ids}
              )
              |> Repo.all()
              |> Map.new(fn {branch_page_id, source_page_id, block_ids} ->
                reverse_map =
                  for {orig_id, copy_id} <- block_ids || %{}, into: %{}, do: {copy_id, orig_id}

                {branch_page_id, {source_page_id, reverse_map}}
              end)
            end

          child_parents =
            from(b in Block,
              where: b.workspace_id == ^workspace_id and b.id in ^all_added_ids,
              select: {b.id, b.parent_id}
            )
            |> Repo.all()
            |> Map.new()

          Enum.reduce_while(added_by_parent, :ok, fn {parent_id, added}, :ok ->
            enclosing_id = Map.get(parent_enclosing_page, parent_id)

            orig_parent_id =
              case Map.get(branches_by_page, enclosing_id) do
                {source_page_id, _reverse_map} when parent_id == enclosing_id ->
                  source_page_id

                {_source_page_id, reverse_map} ->
                  Map.get(reverse_map, parent_id)

                nil ->
                  nil
              end

            allowed_parents =
              if is_binary(orig_parent_id), do: [parent_id, orig_parent_id], else: [parent_id]

            case Enum.find(added, fn cid ->
                   case Map.fetch(child_parents, cid) do
                     {:ok, actual_parent} -> actual_parent not in allowed_parents
                     :error -> true
                   end
                 end) do
              nil -> {:cont, :ok}
              invalid_child_id -> {:halt, forbidden("resource", invalid_child_id, :edit_content)}
            end
          end)

        invalid_id ->
          forbidden("resource", invalid_id, :edit_content)
      end
    end
  end

  defp post_apply_detach_candidate_ids(operations) do
    operations
    |> Enum.flat_map(fn
      %{"command" => "set", "args" => %{"id" => id}} ->
        [id]

      %{"command" => "listRemove", "args" => %{"id" => id}} ->
        [id]

      %{"command" => "update", "pointer" => %{"id" => id}, "args" => args}
      when is_map(args) ->
        if Map.has_key?(args, "parent_id") or Map.has_key?(args, "parentId"),
          do: [id],
          else: []

      _ ->
        []
    end)
    |> Enum.map(&normalize_uuid/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp post_apply_embed_candidate_ids(operations) do
    operations
    |> Enum.flat_map(fn
      %{"command" => "set", "args" => %{"id" => id}} ->
        [id]

      %{"command" => "update", "pointer" => %{"id" => id}, "args" => args}
      when is_map(args) ->
        if args["alive"] == true or Map.has_key?(args, "properties") or
             Map.has_key?(args, "type") or Map.has_key?(args, "parent_id"),
           do: [id],
           else: []

      %{"command" => "listRemove", "args" => %{"id" => id}} ->
        [id]

      op ->
        {child_ids, _parent_id} = moved_children_and_parent(op)
        child_ids
    end)
    |> Enum.map(&normalize_uuid/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp verify_post_apply_detaches(_user, _workspace_id, %{detach_ids: []}), do: :ok

  defp verify_post_apply_detaches(user, workspace_id, %{
         detach_ids: detach_ids,
         before_alive_roots: before_alive_roots
       }) do
    newly_detached_roots =
      from(b in Block,
        where:
          b.workspace_id == ^workspace_id and b.id in ^detach_ids and b.alive == true and
            is_nil(b.parent_id)
      )
      |> Repo.all()
      |> Enum.reject(&MapSet.member?(before_alive_roots, &1.id))

    Enum.reduce_while(newly_detached_roots, :ok, fn block, :ok ->
      case authorize_space_id(user, workspace_id, block.space_id, :create_resource) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp verify_post_apply_embeds(_user, _workspace_id, %{embed_root_ids: []}), do: :ok

  defp verify_post_apply_embeds(user, workspace_id, %{
         embed_root_ids: embed_root_ids,
         before_embeds: before_embeds,
         created_app_ids: created_app_ids
       }) do
    after_embeds = snapshot_embed_states(workspace_id, embed_root_ids)

    exposed_app_ids =
      for {embed_id, after_state} <- after_embeds,
          after_state.effectively_alive? and is_binary(after_state.app_id),
          before_state = Map.get(before_embeds, embed_id),
          is_nil(before_state) or not before_state.effectively_alive? or
            before_state.app_id != after_state.app_id or
            before_state.host_resource_id != after_state.host_resource_id,
          uniq: true,
          do: after_state.app_id

    Enum.reduce_while(exposed_app_ids, :ok, fn app_id, :ok ->
      if MapSet.member?(created_app_ids, app_id) do
        {:cont, :ok}
      else
        with {:ok, _} <- Ecto.UUID.cast(app_id),
             %Block{type: :app, alive: true} = app_block <- cached_block(workspace_id, app_id),
             true <- can?(user, :share_resource, app_block) do
          {:cont, :ok}
        else
          _ -> {:halt, forbidden("resource", app_id, :share_resource)}
        end
      end
    end)
  end

  defp snapshot_embed_states(workspace_id, root_ids) do
    embeds = descendant_embed_blocks(workspace_id, root_ids)

    if embeds == [] do
      %{}
    else
      preload_blocks(embeds)

      Map.new(embeds, fn embed ->
        {embed.id,
         %{
           app_id: embed_app_id_of(embed.properties),
           host_resource_id: authorization_resource(embed).id,
           effectively_alive?: embed.alive and all_ancestors_alive_cached?(embed)
         }}
      end)
    end
  end

  defp descendant_embed_blocks(_workspace_id, []), do: []

  defp descendant_embed_blocks(workspace_id, root_ids) do
    valid_ids =
      root_ids
      |> Enum.uniq()
      |> Enum.filter(&(is_binary(&1) and match?({:ok, _}, Ecto.UUID.cast(&1))))

    if valid_ids == [] do
      []
    else
      ws_bin = Ecto.UUID.dump!(workspace_id)
      root_bins = Enum.map(valid_ids, &Ecto.UUID.dump!/1)

      sql = """
      WITH RECURSIVE sub(id, type, depth) AS (
        SELECT id, type::text, 0
        FROM blocks
        WHERE workspace_id = $1 AND id = ANY($2::uuid[])
          AND type::text NOT IN ('page', 'table', 'conversation', 'agent', 'app')
        UNION
        SELECT b.id, b.type::text, s.depth + 1
        FROM blocks b
        JOIN sub s ON b.parent_id = s.id
        WHERE b.workspace_id = $1 AND s.depth < 64
          AND b.type::text NOT IN ('page', 'table', 'conversation', 'agent', 'app')
      )
      SELECT DISTINCT id FROM sub WHERE type = 'app_embed'
      """

      embed_ids =
        Repo.query!(sql, [ws_bin, root_bins]).rows
        |> Enum.map(fn [id] -> Ecto.UUID.load!(id) end)

      if embed_ids == [] do
        []
      else
        Repo.all(from b in Block, where: b.workspace_id == ^workspace_id and b.id in ^embed_ids)
      end
    end
  end

  defp all_ancestors_alive_cached?(%Block{} = block),
    do:
      do_all_ancestors_alive_cached?(block.workspace_id, block.parent_id, MapSet.new([block.id]))

  defp do_all_ancestors_alive_cached?(_workspace_id, nil, _seen), do: true

  defp do_all_ancestors_alive_cached?(workspace_id, parent_id, seen) do
    if MapSet.member?(seen, parent_id) do
      false
    else
      case cached_block(workspace_id, parent_id) do
        %Block{alive: true, parent_id: next_parent_id} ->
          do_all_ancestors_alive_cached?(
            workspace_id,
            next_parent_id,
            MapSet.put(seen, parent_id)
          )

        _ ->
          false
      end
    end
  end

  defp do_authorize_transactions(user, workspace, payload) do
    if can?(user, :view, workspace) do
      payload
      |> pending_transactions(workspace.id, user.id)
      |> Enum.reduce_while(:ok, fn transaction, :ok ->
        case do_authorize_transaction(user, workspace, transaction) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    else
      forbidden("workspace", workspace.id, :view)
    end
  end

  # Leave already-applied transactions (and duplicate clientTransactionIds within the same
  # request) out of both authorization and `new_ids`, matching `Operations.submit!/2`.
  defp pending_transactions(payload, workspace_id, user_id) do
    transactions = Map.get(payload, "transactions", [])
    device_id = Map.get(payload, "deviceId")

    existing_tx_ids =
      if is_binary(device_id) do
        tx_ids =
          transactions
          |> Enum.map(&Map.get(&1, "clientTransactionId"))
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()

        if tx_ids == [] do
          MapSet.new()
        else
          from(t in Backend.Operations.Transaction,
            where:
              t.workspace_id == ^workspace_id and t.actor_id == ^user_id and
                t.device_id == ^device_id and t.client_transaction_id in ^tx_ids,
            select: t.client_transaction_id
          )
          |> Repo.all()
          |> MapSet.new()
        end
      else
        MapSet.new()
      end

    {pending, _seen} =
      Enum.reduce(transactions, {[], existing_tx_ids}, fn tx, {acc, seen} ->
        case Map.get(tx, "clientTransactionId") do
          tx_id when is_binary(tx_id) and is_binary(device_id) ->
            if MapSet.member?(seen, tx_id) do
              {acc, seen}
            else
              {[tx | acc], MapSet.put(seen, tx_id)}
            end

          _ ->
            {[tx | acc], seen}
        end
      end)

    Enum.reverse(pending)
  end

  defp existing_entity_ids([]), do: MapSet.new()

  defp existing_entity_ids(ids) do
    block_ids =
      from(b in Block, where: b.id in ^ids, select: b.id)
      |> Repo.all()

    row_ids =
      from(r in Backend.Tables.Row, where: r.id in ^ids, select: r.id)
      |> Repo.all()

    MapSet.new(block_ids ++ row_ids)
  end

  defp do_authorize_transaction(user, workspace, transaction) do
    operations = Map.get(transaction, "operations", [])

    # `duplicateTableRow` clones a row's entire subtree, so it cannot be mixed with other
    # commands in the same transaction (which could reparent or revive blocks under the source
    # row before the duplicate runs).
    has_duplicate? = Enum.any?(operations, &(&1["command"] == "duplicateTableRow"))
    has_other? = Enum.any?(operations, &(&1["command"] != "duplicateTableRow"))

    if has_duplicate? and has_other? do
      dup_op = Enum.find(operations, &(&1["command"] == "duplicateTableRow"))
      forbidden("resource", get_in(dup_op, ["pointer", "id"]), :edit_content)
    else
      do_authorize_transaction_ops(user, workspace, operations)
    end
  end

  defp do_authorize_transaction_ops(user, workspace, operations) do
    # Blocks and table rows this transaction creates: checked as they're created.
    # Canonicalize UUIDs and exclude any ID that already exists in `blocks` or `table_rows`.
    set_ids =
      for %{"command" => "set", "args" => %{"id" => id}} <- operations,
          uuid = normalize_uuid(id),
          uuid != nil,
          into: MapSet.new(),
          do: uuid

    row_create_ids =
      for %{"command" => "createTableRow", "pointer" => %{"id" => id}} <- operations,
          uuid = normalize_uuid(id),
          uuid != nil,
          into: MapSet.new(),
          do: uuid

    case Enum.find(set_ids, &MapSet.member?(row_create_ids, &1)) do
      conflict_id when is_binary(conflict_id) ->
        forbidden("resource", conflict_id, :create_resource)

      nil ->
        candidate_new_ids = MapSet.union(set_ids, row_create_ids) |> MapSet.to_list()
        existing_ids = existing_entity_ids(candidate_new_ids)

        new_ids =
          candidate_new_ids
          |> Enum.reject(&MapSet.member?(existing_ids, &1))
          |> MapSet.new()

        future_parents =
          Enum.reduce(operations, %{}, fn operation, parents ->
            case Map.get(operation, "command") do
              "set" ->
                case normalize_uuid(get_in(operation, ["args", "id"])) do
                  nil ->
                    parents

                  id ->
                    parent = normalize_optional_uuid(get_in(operation, ["args", "parent_id"]))
                    Map.put(parents, id, parent)
                end

              "setParent" ->
                case normalize_uuid(get_in(operation, ["pointer", "id"])) do
                  nil ->
                    parents

                  id ->
                    parent = normalize_optional_uuid(get_in(operation, ["args", "parentId"]))
                    Map.put(parents, id, parent)
                end

              _ ->
                parents
            end
          end)

        new_space_ids =
          for %{"command" => "set", "args" => %{"id" => id} = args} <- operations,
              uuid = normalize_uuid(id),
              uuid != nil and MapSet.member?(new_ids, uuid),
              into: %{},
              do: {uuid, normalize_uuid(args["space_id"])}

        new_row_tables =
          for %{
                "command" => "createTableRow",
                "pointer" => %{"id" => id},
                "args" => %{"tableId" => table_id}
              } <- operations,
              uuid = normalize_uuid(id),
              uuid != nil and MapSet.member?(new_ids, uuid),
              into: %{},
              do: {uuid, normalize_optional_uuid(table_id)}

        new_types =
          for %{"command" => "set", "args" => %{"id" => id, "type" => type}} <- operations,
              uuid = normalize_uuid(id),
              uuid != nil and MapSet.member?(new_ids, uuid),
              into: %{},
              do: {uuid, to_string(type)}

        app_ids =
          for %{"command" => "set", "args" => %{"type" => "app", "id" => id}} <- operations,
              uuid = normalize_uuid(id),
              uuid != nil and MapSet.member?(new_ids, uuid),
              into: MapSet.new(),
              do: uuid

        embed_ids =
          for %{"command" => "set", "args" => %{"type" => "app_embed", "id" => id}} <- operations,
              uuid = normalize_uuid(id),
              uuid != nil and MapSet.member?(new_ids, uuid),
              into: MapSet.new(),
              do: uuid

        ctx = %{
          existing_ids: existing_ids,
          new_ids: new_ids,
          future_parents: future_parents,
          new_space_ids: new_space_ids,
          new_row_tables: new_row_tables,
          new_types: new_types,
          app_ids: app_ids,
          embed_ids: embed_ids,
          moved_parents: %{},
          killed_ids: MapSet.new()
        }

        authorize_transaction_ops(operations, user, workspace, ctx)
    end
  end

  defp authorize_transaction_ops([], _user, _workspace, _ctx), do: :ok

  defp authorize_transaction_ops([operation | rest_ops], user, workspace, ctx) do
    with :ok <- authorize_field_types(operation),
         :ok <- authorize_app_management(user, workspace, operation, ctx.app_ids),
         :ok <- authorize_app_tables(user, workspace.id, operation, ctx.app_ids, ctx.new_ids),
         :ok <- authorize_app_embeds(user, workspace.id, operation, ctx, rest_ops),
         :ok <- authorize_type_change(workspace.id, operation, ctx),
         :ok <- authorize_parent_detach(user, workspace.id, operation, ctx, rest_ops),
         :ok <- authorize_operation(user, workspace, operation, ctx) do
      authorize_transaction_ops(
        rest_ops,
        user,
        workspace,
        update_tx_ctx(workspace.id, ctx, operation)
      )
    end
  end

  # Reject non-boolean `alive` (which Ecto would otherwise cast from `"false"`/`"true"`) and
  # malformed `children` lists before authorization branches inspect them.
  defp authorize_field_types(%{"command" => cmd, "args" => args} = operation)
       when cmd in ["set", "update"] and is_map(args) do
    id = get_in(operation, ["pointer", "id"]) || args["id"]

    cond do
      Map.has_key?(args, "alive") and not is_boolean(args["alive"]) ->
        forbidden("resource", id, :edit_content)

      Map.has_key?(args, "children") and
          (not is_list(args["children"]) or not Enum.all?(args["children"], &is_binary/1)) ->
        forbidden("resource", id, :edit_content)

      true ->
        :ok
    end
  end

  defp authorize_field_types(_operation), do: :ok

  @resource_type_strings ~w(page table conversation agent app)

  # Changing a block between a resource type (`page`, `table`, `conversation`, `agent`, `app`)
  # and an ordinary block (or between two different resource types) alters its permission
  # boundary and embed hosting semantics, so it is refused.
  defp authorize_type_change(
         workspace_id,
         %{"command" => "update", "args" => %{"type" => new_type}} = operation,
         ctx
       )
       when is_binary(new_type) or is_atom(new_type) do
    pointer_id = get_in(operation, ["pointer", "id"])
    new_type_str = to_string(new_type)

    old_type_str =
      cond do
        Map.has_key?(ctx.new_types, pointer_id) ->
          Map.get(ctx.new_types, pointer_id)

        is_binary(pointer_id) and match?({:ok, _}, Ecto.UUID.cast(pointer_id)) ->
          case cached_block(workspace_id, pointer_id) do
            %Block{type: type} -> Atom.to_string(type)
            nil -> nil
          end

        true ->
          nil
      end

    if is_binary(old_type_str) and old_type_str != new_type_str and
         (old_type_str in @resource_type_strings or new_type_str in @resource_type_strings) do
      forbidden("resource", pointer_id, :manage_resource_permissions)
    else
      :ok
    end
  end

  defp authorize_type_change(_workspace_id, _operation, _ctx), do: :ok

  defp update_tx_ctx(workspace_id, ctx, operation) do
    moved_parents =
      track_moved_parents(workspace_id, ctx.moved_parents, ctx.killed_ids, operation)

    killed_ids = track_killed_ids(ctx.killed_ids, operation)
    %{ctx | moved_parents: moved_parents, killed_ids: killed_ids}
  end

  defp track_killed_ids(killed_ids, %{"command" => "update", "args" => %{"alive" => false}} = op) do
    case get_in(op, ["pointer", "id"]) do
      id when is_binary(id) -> MapSet.put(killed_ids, id)
      _ -> killed_ids
    end
  end

  defp track_killed_ids(killed_ids, %{"command" => "update", "args" => %{"alive" => true}} = op) do
    case get_in(op, ["pointer", "id"]) do
      id when is_binary(id) -> MapSet.delete(killed_ids, id)
      _ -> killed_ids
    end
  end

  defp track_killed_ids(killed_ids, %{"command" => "insertChildrenAfter"} = op) do
    {child_ids, _parent_id} = moved_children_and_parent(op)
    Enum.reduce(child_ids, killed_ids, &MapSet.delete(&2, &1))
  end

  defp track_killed_ids(killed_ids, _op), do: killed_ids

  defp track_moved_parents(
         _workspace_id,
         moved_parents,
         _killed_ids,
         %{"command" => "update", "args" => %{"parent_id" => nil}} = op
       ) do
    case get_in(op, ["pointer", "id"]) do
      id when is_binary(id) -> Map.put(moved_parents, id, nil)
      _ -> moved_parents
    end
  end

  defp track_moved_parents(
         workspace_id,
         moved_parents,
         killed_ids,
         %{"command" => "listRemove"} = op
       ) do
    parent_id = get_in(op, ["pointer", "id"])
    child_id = get_in(op, ["args", "id"])

    if is_binary(child_id) and not MapSet.member?(killed_ids, child_id) and
         match?({:ok, _}, Ecto.UUID.cast(child_id)) do
      case cached_block(workspace_id, child_id) do
        %Block{alive: true} = block ->
          if Map.get(moved_parents, child_id, block.parent_id) == parent_id,
            do: Map.put(moved_parents, child_id, nil),
            else: moved_parents

        _ ->
          moved_parents
      end
    else
      moved_parents
    end
  end

  defp track_moved_parents(_workspace_id, moved_parents, _killed_ids, operation) do
    case moved_children_and_parent(operation) do
      {[], _} ->
        moved_parents

      {child_ids, parent_id} when is_binary(parent_id) ->
        Enum.reduce(child_ids, moved_parents, &Map.put(&2, &1, parent_id))

      _ ->
        moved_parents
    end
  end

  defp moved_children_and_parent(%{"command" => "setParent"} = operation) do
    child_id = get_in(operation, ["pointer", "id"])
    parent_id = get_in(operation, ["args", "parentId"])
    {if(is_binary(child_id), do: [child_id], else: []), parent_id}
  end

  defp moved_children_and_parent(%{"command" => cmd} = operation)
       when cmd in ["listAfter", "listBefore"] do
    parent_id = get_in(operation, ["pointer", "id"])
    child_id = get_in(operation, ["args", "id"])
    {if(is_binary(child_id), do: [child_id], else: []), parent_id}
  end

  defp moved_children_and_parent(%{"command" => "insertChildrenAfter"} = operation) do
    parent_id = get_in(operation, ["pointer", "id"])
    ids = get_in(operation, ["args", "ids"])
    child_ids = if is_list(ids), do: Enum.filter(ids, &is_binary/1), else: []
    {child_ids, parent_id}
  end

  defp moved_children_and_parent(_operation), do: {[], nil}

  defp detaching_list_remove?(
         workspace_id,
         parent_id,
         child_id,
         killed_ids,
         moved_parents,
         rest_ops
       ) do
    is_binary(child_id) and
      not MapSet.member?(killed_ids, child_id) and
      not reparented_in_ops?(child_id, rest_ops) and
      match?({:ok, _}, Ecto.UUID.cast(child_id)) and
      case cached_block(workspace_id, child_id) do
        %Block{alive: true} = block ->
          Map.get(moved_parents, child_id, block.parent_id) == parent_id

        _ ->
          false
      end
  end

  defp reparented_in_ops?(child_id, ops) do
    Enum.any?(ops, fn op ->
      case moved_children_and_parent(op) do
        {child_ids, parent_id} when is_binary(parent_id) -> child_id in child_ids
        _ -> false
      end
    end)
  end

  defp authorize_parent_detach(
         user,
         workspace_id,
         %{"command" => "update", "args" => args} = operation,
         ctx,
         _rest_ops
       )
       when is_map(args) do
    pointer_id = get_in(operation, ["pointer", "id"])

    cond do
      Map.has_key?(args, "parentId") ->
        forbidden("resource", pointer_id, :create_child)

      Map.has_key?(args, "parent_id") ->
        case Map.get(args, "parent_id") do
          nil ->
            authorize_detach_to_space_root(
              user,
              workspace_id,
              pointer_id,
              ctx.new_ids,
              ctx.new_space_ids
            )

          _non_nil ->
            forbidden("resource", pointer_id, :create_child)
        end

      true ->
        :ok
    end
  end

  defp authorize_parent_detach(
         user,
         workspace_id,
         %{"command" => "listRemove"} = operation,
         ctx,
         rest_ops
       ) do
    parent_id = get_in(operation, ["pointer", "id"])
    child_id = get_in(operation, ["args", "id"])

    if detaching_list_remove?(
         workspace_id,
         parent_id,
         child_id,
         ctx.killed_ids,
         ctx.moved_parents,
         rest_ops
       ) do
      authorize_detach_to_space_root(
        user,
        workspace_id,
        child_id,
        ctx.new_ids,
        ctx.new_space_ids
      )
    else
      :ok
    end
  end

  defp authorize_parent_detach(_user, _workspace_id, _operation, _ctx, _rest_ops), do: :ok

  defp authorize_detach_to_space_root(user, workspace_id, pointer_id, new_ids, new_space_ids) do
    cond do
      MapSet.member?(new_ids, pointer_id) ->
        authorize_space_id(
          user,
          workspace_id,
          Map.get(new_space_ids, pointer_id),
          :create_resource
        )

      is_binary(pointer_id) and match?({:ok, _}, Ecto.UUID.cast(pointer_id)) ->
        case cached_block(workspace_id, pointer_id) do
          %Block{parent_id: nil} ->
            :ok

          %Block{space_id: space_id} ->
            authorize_space_id(user, workspace_id, space_id, :create_resource)

          nil ->
            forbidden("resource", pointer_id, :create_resource)
        end

      true ->
        forbidden("resource", pointer_id, :create_resource)
    end
  end

  defp authorize_operation(user, workspace, operation, ctx) do
    %{
      existing_ids: existing_ids,
      new_ids: new_ids,
      future_parents: future_parents,
      new_space_ids: new_space_ids,
      new_row_tables: new_row_tables,
      moved_parents: moved_parents
    } = ctx

    command = Map.get(operation, "command")
    pointer_id = get_in(operation, ["pointer", "id"])
    args = Map.get(operation, "args", %{})

    cond do
      command == "pageOpened" ->
        authorize_block_id(user, workspace.id, pointer_id, :view, new_ids)

      command in ["sidebarAddPrivatePage", "sidebarAddFavorite"] ->
        authorize_block_id(user, workspace.id, args["pageBlockId"], :view, new_ids)

      command in ["sidebarMoveItem", "sidebarRemoveItem", "sidebarSetLayout"] ->
        :ok

      command == "set" ->
        raw_target_id = args["id"]
        target_id = normalize_uuid(raw_target_id)
        canonical_pointer_id = normalize_uuid(pointer_id)

        cond do
          is_nil(target_id) ->
            forbidden("resource", raw_target_id || pointer_id, :edit_content)

          not is_nil(pointer_id) and canonical_pointer_id != target_id ->
            forbidden("resource", target_id, :edit_content)

          true ->
            case cached_block(workspace.id, target_id) do
              %Block{} = existing ->
                if can?(user, :edit_content, existing),
                  do: :ok,
                  else: forbidden("resource", existing.id, :edit_content)

              nil ->
                raw_parent_id =
                  case Map.fetch(args, "parent_id") do
                    {:ok, nil} -> Map.get(future_parents, target_id)
                    {:ok, val} -> val
                    :error -> Map.get(future_parents, target_id)
                  end

                cond do
                  is_nil(raw_parent_id) ->
                    authorize_space_id(user, workspace.id, args["space_id"], :create_resource)

                  true ->
                    case normalize_uuid(raw_parent_id) do
                      nil ->
                        forbidden("resource", raw_parent_id, :create_child)

                      parent_id ->
                        authorize_creation_parent(
                          user,
                          workspace.id,
                          parent_id,
                          new_ids,
                          future_parents,
                          new_space_ids,
                          new_row_tables,
                          MapSet.new([target_id])
                        )
                    end
                end
            end
        end

      command == "update" and args["alive"] == false ->
        authorize_block_id(user, workspace.id, pointer_id, :delete_content, new_ids)

      command in @table_schema_commands ->
        if app_owned_table?(workspace.id, args["tableId"]) do
          {:error,
           {:forbidden,
            %{
              scopeType: "resource",
              scopeId: args["tableId"],
              capability: "schema_owned_by_app"
            }}}
        else
          authorize_block_id(user, workspace.id, args["tableId"], :manage_resource, new_ids)
        end

      command in @table_view_admin_commands ->
        authorize_block_id(user, workspace.id, args["tableId"], :manage_resource, new_ids)

      command == "createTableRow" ->
        canonical_row_id = normalize_uuid(pointer_id)

        if is_nil(canonical_row_id) or MapSet.member?(existing_ids, canonical_row_id) do
          forbidden("resource", pointer_id, :edit_content)
        else
          authorize_block_id(user, workspace.id, args["tableId"], :edit_content, new_ids)
        end

      command == "duplicateTableRow" ->
        authorize_duplicate_row(user, workspace, pointer_id, args, existing_ids, new_ids)

      command == "deleteTableRow" ->
        [{pointer_id, :delete_content}, {args["tableId"], :edit_content}]
        |> authorize_requirements(user, workspace.id, new_ids)

      command == "permanentlyDeleteTableRow" ->
        [{pointer_id, :delete_content}, {args["tableId"], :edit_content}]
        |> authorize_requirements(user, workspace.id, new_ids)

      command in ["updateTaskSource", "deleteTaskSource"] ->
        authorize_task_source(user, workspace.id, pointer_id, :manage_resource)

      command == "addTaskViewSource" ->
        authorize_task_source(user, workspace.id, args["taskSourceId"], :view)

      command == "removeTaskViewSource" ->
        authorize_task_view_source(user, workspace.id, pointer_id)

      command == "update" and is_map(args["properties"]) and
          not is_nil(view_table_id(workspace.id, pointer_id)) ->
        [{pointer_id, :edit_content}, {view_table_id(workspace.id, pointer_id), :edit_content}]
        |> authorize_requirements(user, workspace.id, new_ids)

      command in ["listAfter", "listBefore", "insertChildrenAfter"] ->
        {child_ids, parent_id} = moved_children_and_parent(operation)

        cond do
          view?(workspace.id, parent_id) ->
            forbidden("resource", parent_id, :create_child)

          Enum.any?(child_ids, &parent_cycle?(workspace.id, &1, parent_id, moved_parents)) ->
            forbidden("resource", parent_id, :create_child)

          true ->
            reqs =
              [{parent_id, :edit_content}]
              |> add_requirements(child_ids, :edit_content)

            reqs =
              if reparenting_into?(workspace.id, child_ids, parent_id, new_ids, moved_parents) do
                [{parent_id, :create_child} | reqs]
              else
                reqs
              end

            authorize_requirements(reqs, user, workspace.id, new_ids)
        end

      command == "listRemove" ->
        [{pointer_id, :edit_content}, {args["id"], :edit_content}]
        |> authorize_requirements(user, workspace.id, new_ids)

      command in @row_cell_commands and is_binary(args["rowId"]) ->
        [{args["rowId"], :edit_content}]
        |> add_requirement(args["targetRowId"], :view)
        |> add_requirements(relation_targets(workspace.id, args), :view)
        |> authorize_requirements(user, workspace.id, new_ids)

      command == "setParent" and
          (view?(workspace.id, args["parentId"]) or
             parent_cycle?(workspace.id, pointer_id, args["parentId"], moved_parents)) ->
        forbidden("resource", args["parentId"], :create_child)

      true ->
        [{pointer_id, :edit_content}]
        |> add_requirement(args["parentId"], :create_child)
        |> add_requirements(args["ids"], :edit_content)
        |> add_requirement(args["tableId"], :edit_content)
        |> add_requirement(args["sourceTableId"], :edit_content)
        |> add_requirement(args["targetTableId"], :edit_content)
        |> add_requirement(args["rowId"], :edit_content)
        |> add_requirement(args["targetRowId"], :view)
        |> authorize_requirements(user, workspace.id, new_ids)
    end
  end

  # Creating, modifying, renaming, moving, or deleting an app block requires the workspace-level
  # `:manage_apps` capability in addition to normal resource/space permissions, since apps execute
  # server functions with `ctx.auth` (including caller group memberships).
  defp authorize_app_management(user, workspace, operation, app_ids) do
    if app_write?(workspace.id, operation, app_ids) do
      if can?(user, :manage_apps, workspace),
        do: :ok,
        else: forbidden("workspace", workspace.id, :manage_apps)
    else
      :ok
    end
  end

  defp app_write?(workspace_id, operation, app_ids) do
    command = Map.get(operation, "command")
    id = get_in(operation, ["pointer", "id"])
    args = Map.get(operation, "args", %{})

    case command do
      "set" ->
        args["type"] == "app" or app_block?(workspace_id, id, app_ids) or
          app_block?(workspace_id, args["parent_id"], app_ids)

      "update" ->
        args["type"] == "app" or app_block?(workspace_id, id, app_ids)

      "textUpdate" ->
        app_block?(workspace_id, id, app_ids)

      "listRemove" ->
        app_block?(workspace_id, id, app_ids) or app_block?(workspace_id, args["id"], app_ids)

      cmd when cmd in ["setParent", "listAfter", "listBefore", "insertChildrenAfter"] ->
        {child_ids, parent_id} = moved_children_and_parent(operation)

        app_block?(workspace_id, parent_id, app_ids) or
          Enum.any?(child_ids, &app_block?(workspace_id, &1, app_ids))

      _ ->
        false
    end
  end

  defp app_block?(workspace_id, id, app_ids) do
    is_binary(id) and
      (MapSet.member?(app_ids, id) or
         (match?({:ok, _}, Ecto.UUID.cast(id)) and
            cached({:app_block?, id}, fn ->
              Repo.exists?(
                from b in Block,
                  where: b.id == ^id and b.workspace_id == ^workspace_id and b.type == :app
              )
            end)))
  end

  # An app (`Backend.Apps`) binds to tables: writing its page (creating it, changing its
  # bound tables or restoring it) takes editing each listed table, on top of the page.
  defp authorize_app_tables(user, workspace_id, operation, app_ids, new_ids) do
    case app_tables(workspace_id, operation, app_ids) do
      nil ->
        :ok

      table_ids ->
        Enum.reduce_while(table_ids, :ok, fn table_id, :ok ->
          case authorize_block_id(user, workspace_id, table_id, :edit_content, new_ids) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
        end)
    end
  end

  defp app_tables(
         _workspace_id,
         %{"command" => "set", "args" => %{"type" => "app"} = args},
         _
       ),
       do: tables_of(args["properties"])

  defp app_tables(workspace_id, %{"command" => "update"} = operation, app_ids) do
    args = Map.get(operation, "args", %{})
    id = get_in(operation, ["pointer", "id"])

    writes? =
      Map.has_key?(args, "properties") or args["alive"] == true or args["type"] == "app"

    existing =
      if is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id)),
        do: cached_block(workspace_id, id),
        else: nil

    is_app? =
      args["type"] == "app" or MapSet.member?(app_ids, id) or
        (match?(%Block{type: :app}, existing) and not is_map_key(args, "type"))

    if writes? and is_app? do
      effective_props =
        case {existing, Map.get(args, "properties")} do
          {%Block{type: :app, properties: old_props}, incoming} when is_map(incoming) ->
            Map.merge(old_props || %{}, incoming)

          {_, incoming} when is_map(incoming) ->
            incoming

          {%Block{properties: old_props}, _} ->
            old_props

          _ ->
            nil
        end

      tables_of(effective_props)
    else
      nil
    end
  end

  defp app_tables(workspace_id, %{"command" => "insertChildrenAfter"} = operation, _app_ids) do
    {child_ids, _parent_id} = moved_children_and_parent(operation)

    table_ids =
      Enum.flat_map(child_ids, fn child_id ->
        case (is_binary(child_id) and match?({:ok, _}, Ecto.UUID.cast(child_id))) &&
               cached_block(workspace_id, child_id) do
          %Block{type: :app, alive: false} = block -> tables_of(block.properties)
          _ -> []
        end
      end)

    if table_ids == [], do: nil, else: table_ids
  end

  defp app_tables(_workspace_id, _operation, _app_ids), do: nil

  defp tables_of(%{"tables" => tables}) when is_list(tables),
    do: for(%{"tableId" => id} when is_binary(id) <- tables, do: id)

  defp tables_of(_properties), do: []

  # Embedding an app onto a page grants viewers of that page access to interact with the embedded
  # app entry (`Backend.Apps.open/3`), so creating, configuring, restoring, detaching, or moving an
  # `app_embed` (or a non-resource container holding one) to a different host page requires
  # `:share_resource` on the target app.
  defp authorize_app_embeds(user, workspace_id, operation, ctx, rest_ops) do
    operation
    |> then(&embed_target_app_ids(workspace_id, &1, ctx, rest_ops))
    |> Enum.uniq()
    |> Enum.reduce_while(:ok, fn app_id, :ok ->
      if MapSet.member?(ctx.app_ids, app_id) do
        {:cont, :ok}
      else
        with {:ok, _} <- Ecto.UUID.cast(app_id),
             %Block{type: :app, alive: true} = app_block <-
               cached_block(workspace_id, app_id),
             true <- can?(user, :share_resource, app_block) do
          {:cont, :ok}
        else
          _ -> {:halt, forbidden("resource", app_id, :share_resource)}
        end
      end
    end)
  end

  defp embed_target_app_ids(
         _workspace_id,
         %{"command" => "set", "args" => %{"type" => "app_embed"} = args},
         _ctx,
         _rest_ops
       ),
       do: List.wrap(embed_app_id_of(args["properties"]))

  defp embed_target_app_ids(
         workspace_id,
         %{"command" => "update"} = operation,
         ctx,
         _rest_ops
       ) do
    args = Map.get(operation, "args", %{})
    id = get_in(operation, ["pointer", "id"])

    writes? =
      Map.has_key?(args, "properties") or args["alive"] == true or args["type"] == "app_embed" or
        Map.has_key?(args, "parent_id")

    existing =
      if is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id)),
        do: cached_block(workspace_id, id),
        else: nil

    is_embed? =
      args["type"] == "app_embed" or MapSet.member?(ctx.embed_ids, id) or
        (match?(%Block{type: :app_embed}, existing) and not is_map_key(args, "type"))

    cond do
      not writes? ->
        []

      is_embed? ->
        props =
          if Map.has_key?(args, "properties"),
            do: args["properties"],
            else: existing && existing.properties

        List.wrap(embed_app_id_of(props))

      (Map.has_key?(args, "parent_id") or args["alive"] == true) and match?(%Block{}, existing) ->
        nested_embed_app_ids(workspace_id, existing)

      true ->
        []
    end
  end

  defp embed_target_app_ids(
         workspace_id,
         %{"command" => "listRemove"} = operation,
         ctx,
         rest_ops
       ) do
    parent_id = get_in(operation, ["pointer", "id"])
    child_id = get_in(operation, ["args", "id"])

    if detaching_list_remove?(
         workspace_id,
         parent_id,
         child_id,
         ctx.killed_ids,
         ctx.moved_parents,
         rest_ops
       ) do
      case cached_block(workspace_id, child_id) do
        %Block{} = block -> nested_embed_app_ids(workspace_id, block)
        nil -> []
      end
    else
      []
    end
  end

  defp embed_target_app_ids(
         workspace_id,
         %{"command" => cmd} = operation,
         ctx,
         _rest_ops
       )
       when cmd in ["setParent", "listAfter", "listBefore", "insertChildrenAfter"] do
    {child_ids, parent_id} = moved_children_and_parent(operation)

    new_parent_resource_id =
      if is_binary(parent_id) and not MapSet.member?(ctx.new_ids, parent_id) and
           match?({:ok, _}, Ecto.UUID.cast(parent_id)) do
        case cached_block(workspace_id, parent_id) do
          %Block{} = new_parent -> authorization_resource(new_parent).id
          nil -> nil
        end
      end

    Enum.flat_map(child_ids, fn child_id ->
      with true <- is_binary(child_id) and match?({:ok, _}, Ecto.UUID.cast(child_id)),
           %Block{} = block <- cached_block(workspace_id, child_id) do
        reviving? = cmd == "insertChildrenAfter" and not block.alive

        same_host? =
          not is_nil(new_parent_resource_id) and
            authorization_resource(block).id == new_parent_resource_id

        if not reviving? and same_host? do
          []
        else
          nested_embed_app_ids(workspace_id, block)
        end
      else
        _ -> []
      end
    end)
  end

  defp embed_target_app_ids(_workspace_id, _operation, _ctx, _rest_ops), do: []

  defp nested_embed_app_ids(_workspace_id, %Block{type: :app_embed} = block),
    do: List.wrap(embed_app_id_of(block.properties))

  defp nested_embed_app_ids(_workspace_id, %Block{type: type}) when type in @resource_types,
    do: []

  defp nested_embed_app_ids(workspace_id, %Block{id: root_id}) do
    cached({:nested_embed_app_ids, root_id}, fn ->
      ws_bin = Ecto.UUID.dump!(workspace_id)
      root_bin = Ecto.UUID.dump!(root_id)

      # Walk descendant non-resource blocks (stopping at nested pages/tables/apps/etc.)
      # to find any alive `app_embed` blocks whose host resource moves with `root_id`.
      sql = """
      WITH RECURSIVE sub(id, type, properties, depth) AS (
        SELECT id, type::text, properties, 0
        FROM blocks
        WHERE workspace_id = $1 AND parent_id = $2 AND alive = TRUE
          AND type::text NOT IN ('page', 'table', 'conversation', 'agent', 'app')
        UNION
        SELECT b.id, b.type::text, b.properties, s.depth + 1
        FROM blocks b
        JOIN sub s ON b.parent_id = s.id
        WHERE b.workspace_id = $1 AND b.alive = TRUE AND s.depth < 64
          AND b.type::text NOT IN ('page', 'table', 'conversation', 'agent', 'app')
      )
      SELECT DISTINCT properties->>'appId'
      FROM sub
      WHERE type = 'app_embed' AND properties->>'appId' IS NOT NULL AND properties->>'appId' <> ''
      """

      Repo.query!(sql, [ws_bin, root_bin]).rows
      |> Enum.map(fn [app_id] -> app_id end)
    end)
  end

  defp embed_app_id_of(%{"appId" => id}) when is_binary(id) and id != "", do: id
  defp embed_app_id_of(_properties), do: nil

  defp app_owned_table?(workspace_id, table_id) when is_binary(table_id) do
    case Ecto.UUID.cast(table_id) do
      {:ok, _} ->
        cached({:app_owned_table?, table_id}, fn ->
          Backend.Apps.owning_app_id(workspace_id, table_id) != nil
        end)

      :error ->
        false
    end
  end

  defp app_owned_table?(_workspace_id, _table_id), do: false

  # Views hold no blocks.
  defp view?(workspace_id, id) do
    is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id)) and
      cached({:view_block?, id}, fn ->
        Repo.exists?(
          from b in Block,
            where: b.id == ^id and b.workspace_id == ^workspace_id and b.type == :table_view
        )
      end)
  end

  defp view_table_id(workspace_id, view_id) do
    cached({:view_table, view_id}, fn ->
      case is_binary(view_id) && Repo.get_by(Block, id: view_id, workspace_id: workspace_id) do
        %Block{type: :table_view, properties: %{"tableBlockId" => table_id}} -> table_id
        _ -> nil
      end
    end)
  end

  defp authorize_requirements(requirements, user, workspace_id, new_ids) do
    requirements
    |> Enum.reject(fn {id, _capability} -> is_nil(id) or MapSet.member?(new_ids, id) end)
    |> Enum.uniq()
    |> Enum.reduce_while(:ok, fn {id, capability}, :ok ->
      case authorize_block_id(user, workspace_id, id, capability, new_ids) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp authorize_block_id(_user, _workspace_id, nil, _capability, _new_ids),
    do: forbidden("resource", nil, :view)

  defp authorize_block_id(user, workspace_id, id, capability, new_ids) do
    cond do
      MapSet.member?(new_ids, id) ->
        :ok

      Ecto.UUID.cast(id) == :error ->
        :ok

      true ->
        case cached_block(workspace_id, id) do
          %Block{} = block ->
            if can?(user, capability, block),
              do: :ok,
              else: forbidden("resource", authorization_resource(block).id, capability)

          nil ->
            authorize_pageless_row_id(user, workspace_id, id, capability, new_ids)
        end
    end
  end

  # Pageless table rows have no `blocks` entry and inherit their table's permissions.
  defp authorize_pageless_row_id(user, workspace_id, id, capability, new_ids) do
    case cached({:table_row_table_id, id}, fn ->
           Repo.one(
             from row in Backend.Tables.Row,
               where: row.id == ^id and row.workspace_id == ^workspace_id,
               select: row.table_id
           )
         end) do
      nil -> :ok
      table_id -> authorize_block_id(user, workspace_id, table_id, capability, new_ids)
    end
  end

  defp authorize_space_id(user, workspace_id, space_id, capability) when is_binary(space_id) do
    case Ecto.UUID.cast(space_id) do
      {:ok, canonical_space_id} ->
        case Repo.get_by(Space, id: canonical_space_id, workspace_id: workspace_id) do
          %Space{} = space ->
            if can?(user, capability, space),
              do: :ok,
              else: forbidden("space", space.id, capability)

          nil ->
            forbidden("space", canonical_space_id, capability)
        end

      :error ->
        forbidden("space", space_id, capability)
    end
  end

  defp authorize_space_id(_user, _workspace_id, space_id, capability),
    do: forbidden("space", space_id, capability)

  defp authorize_duplicate_row(user, workspace, pointer_id, args, existing_ids, new_ids) do
    canonical_new_id = normalize_uuid(pointer_id)
    source_row_id = normalize_uuid(args["sourceRowId"])
    table_id = args["tableId"]

    cond do
      is_nil(canonical_new_id) or MapSet.member?(existing_ids, canonical_new_id) or
          MapSet.member?(existing_entity_ids([canonical_new_id]), canonical_new_id) ->
        forbidden("resource", pointer_id, :edit_content)

      is_nil(source_row_id) ->
        forbidden("resource", args["sourceRowId"], :view)

      true ->
        with :ok <- authorize_block_id(user, workspace.id, table_id, :edit_content, new_ids),
             :ok <- authorize_existing_row_view(user, workspace.id, source_row_id, table_id) do
          authorize_duplicate_subtree(user, workspace, source_row_id)
        end
    end
  end

  defp authorize_existing_row_view(user, workspace_id, source_row_id, table_id) do
    case cached_block(workspace_id, source_row_id) do
      %Block{} = page ->
        cond do
          not can?(user, :view, page) ->
            forbidden("resource", authorization_resource(page).id, :view)

          page.permission_mode == "restricted" and not can?(user, :share_resource, page) ->
            # Duplicating a restricted row creates an inherited copy visible to table viewers.
            forbidden("resource", page.id, :share_resource)

          true ->
            :ok
        end

      nil ->
        case Repo.one(
               from row in Backend.Tables.Row,
                 where: row.id == ^source_row_id and row.workspace_id == ^workspace_id,
                 select: {row.table_id, row.restricted}
             ) do
          {_row_table_id, true} ->
            # Restricted row whose page block is missing must fail closed.
            forbidden("resource", source_row_id, :view)

          {row_table_id, false} ->
            if is_binary(table_id) and row_table_id == table_id do
              case cached_block(workspace_id, row_table_id) do
                %Block{} = table ->
                  if can?(user, :view, table),
                    do: :ok,
                    else: forbidden("resource", table.id, :view)

                nil ->
                  forbidden("resource", source_row_id, :view)
              end
            else
              forbidden("resource", source_row_id, :view)
            end

          nil ->
            forbidden("resource", source_row_id, :view)
        end
    end
  end

  defp authorize_duplicate_subtree(user, workspace, source_row_id) do
    case cached_block(workspace.id, source_row_id) do
      %Block{} = source_page ->
        descendants = alive_descendant_blocks(workspace.id, source_page.id)
        preload_blocks(descendants)

        Enum.reduce_while(descendants, :ok, fn desc, :ok ->
          cond do
            not can?(user, :view, desc) ->
              {:halt, forbidden("resource", authorization_resource(desc).id, :view)}

            desc.permission_mode == "restricted" and not can?(user, :share_resource, desc) ->
              {:halt, forbidden("resource", desc.id, :share_resource)}

            desc.type == :app and not can?(user, :manage_apps, workspace) ->
              {:halt, forbidden("workspace", workspace.id, :manage_apps)}

            desc.type == :app_embed ->
              case embed_app_id_of(desc.properties) do
                nil ->
                  {:cont, :ok}

                app_id ->
                  with {:ok, _} <- Ecto.UUID.cast(app_id),
                       %Block{type: :app, alive: true} = app_block <-
                         cached_block(workspace.id, app_id),
                       true <- can?(user, :share_resource, app_block) do
                    {:cont, :ok}
                  else
                    _ -> {:halt, forbidden("resource", app_id, :share_resource)}
                  end
              end

            true ->
              {:cont, :ok}
          end
        end)

      nil ->
        :ok
    end
  end

  defp alive_descendant_blocks(workspace_id, root_id) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    root_bin = Ecto.UUID.dump!(root_id)

    sql = """
    WITH RECURSIVE sub(id, depth) AS (
      SELECT id, 0
      FROM blocks
      WHERE workspace_id = $1 AND parent_id = $2 AND alive = TRUE
      UNION
      SELECT b.id, s.depth + 1
      FROM blocks b
      JOIN sub s ON b.parent_id = s.id
      WHERE b.workspace_id = $1 AND b.alive = TRUE AND s.depth < 64
    )
    SELECT DISTINCT id FROM sub
    """

    ids =
      Repo.query!(sql, [ws_bin, root_bin]).rows
      |> Enum.map(fn [id] -> Ecto.UUID.load!(id) end)

    if ids == [] do
      []
    else
      Repo.all(from b in Block, where: b.workspace_id == ^workspace_id and b.id in ^ids)
    end
  end

  defp authorize_creation_parent(
         user,
         workspace_id,
         parent_id,
         new_ids,
         future_parents,
         new_space_ids,
         new_row_tables,
         seen
       ) do
    cond do
      not is_binary(parent_id) or MapSet.member?(seen, parent_id) or
          view?(workspace_id, parent_id) ->
        forbidden("resource", parent_id, :create_child)

      MapSet.member?(new_ids, parent_id) ->
        case Map.fetch(new_row_tables, parent_id) do
          {:ok, :invalid} ->
            forbidden("resource", parent_id, :create_child)

          {:ok, nil} ->
            forbidden("resource", parent_id, :create_child)

          {:ok, table_id} ->
            authorize_creation_parent(
              user,
              workspace_id,
              table_id,
              new_ids,
              future_parents,
              new_space_ids,
              new_row_tables,
              MapSet.put(seen, parent_id)
            )

          :error ->
            case Map.get(future_parents, parent_id) do
              nil ->
                authorize_space_id(
                  user,
                  workspace_id,
                  Map.get(new_space_ids, parent_id),
                  :create_resource
                )

              :invalid ->
                forbidden("resource", parent_id, :create_child)

              next_parent_id ->
                authorize_creation_parent(
                  user,
                  workspace_id,
                  next_parent_id,
                  new_ids,
                  future_parents,
                  new_space_ids,
                  new_row_tables,
                  MapSet.put(seen, parent_id)
                )
            end
        end

      true ->
        authorize_existing_creation_parent(user, workspace_id, parent_id)
    end
  end

  # Creation parents must exist in this workspace (fail closed on unknown/foreign parent IDs).
  defp authorize_existing_creation_parent(user, workspace_id, parent_id) do
    case cached_block(workspace_id, parent_id) do
      %Block{} = block ->
        if can?(user, :create_child, block),
          do: :ok,
          else: forbidden("resource", authorization_resource(block).id, :create_child)

      nil ->
        case cached({:table_row_table_id, parent_id}, fn ->
               Repo.one(
                 from row in Backend.Tables.Row,
                   where: row.id == ^parent_id and row.workspace_id == ^workspace_id,
                   select: row.table_id
               )
             end) do
          nil ->
            forbidden("resource", parent_id, :create_child)

          table_id ->
            authorize_existing_creation_parent(user, workspace_id, table_id)
        end
    end
  end

  defp reparenting_into?(workspace_id, child_ids, parent_id, new_ids, moved_parents) do
    Enum.any?(child_ids, fn child_id ->
      not MapSet.member?(new_ids, child_id) and
        case Map.fetch(moved_parents, child_id) do
          {:ok, current_parent} ->
            current_parent != parent_id

          :error ->
            case (is_binary(child_id) and match?({:ok, _}, Ecto.UUID.cast(child_id))) &&
                   cached_block(workspace_id, child_id) do
              %Block{parent_id: current_parent} -> current_parent != parent_id
              _ -> false
            end
        end
    end)
  end

  defp parent_cycle?(_workspace_id, child_id, parent_id, _moved_parents)
       when not is_binary(child_id) or not is_binary(parent_id),
       do: false

  defp parent_cycle?(_workspace_id, id, id, _moved_parents), do: true

  defp parent_cycle?(workspace_id, child_id, parent_id, moved_parents) do
    case {normalize_uuid(child_id), normalize_uuid(parent_id)} do
      {nil, _} ->
        false

      {_, nil} ->
        false

      {same, same} ->
        true

      {child, parent} ->
        ancestor_contains?(workspace_id, parent, child, moved_parents, MapSet.new(), 0)
    end
  end

  defp ancestor_contains?(_workspace_id, nil, _target, _moved_parents, _seen, _depth), do: false

  defp ancestor_contains?(
         _workspace_id,
         _current,
         _target,
         _moved_parents,
         _seen,
         @max_page_depth
       ),
       do: true

  defp ancestor_contains?(workspace_id, current, target, moved_parents, seen, depth) do
    cond do
      current == target ->
        true

      MapSet.member?(seen, current) ->
        false

      true ->
        next_parent =
          case Map.fetch(moved_parents, current) do
            {:ok, moved_parent} ->
              moved_parent

            :error ->
              case cached_block(workspace_id, current) do
                %Block{parent_id: p} -> p
                nil -> nil
              end
          end

        ancestor_contains?(
          workspace_id,
          next_parent,
          target,
          moved_parents,
          MapSet.put(seen, current),
          depth + 1
        )
    end
  end

  defp normalize_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp normalize_uuid(_id), do: nil

  defp normalize_optional_uuid(nil), do: nil

  defp normalize_optional_uuid(id) do
    normalize_uuid(id) || :invalid
  end

  defp authorize_task_source(user, workspace_id, source_id, capability) do
    with %TaskSource{} = source <-
           Repo.get_by(TaskSource, id: source_id, workspace_id: workspace_id, alive: true),
         %Block{} = table <- Repo.get_by(Block, id: source.table_id, workspace_id: workspace_id),
         true <- can?(user, capability, table) do
      :ok
    else
      _ -> forbidden("resource", source_id, capability)
    end
  end

  defp authorize_task_view_source(user, workspace_id, membership_id) do
    with %TaskViewSource{} = membership <-
           Repo.get_by(TaskViewSource,
             id: membership_id,
             workspace_id: workspace_id,
             user_id: user.id,
             alive: true
           ) do
      authorize_task_source(user, workspace_id, membership.task_source_id, :view)
    else
      _ -> forbidden("resource", membership_id, :view)
    end
  end

  defp forbidden(scope_type, scope_id, capability) do
    {:error,
     {:forbidden,
      %{
        scopeType: scope_type,
        scopeId: scope_id,
        capability: Atom.to_string(capability)
      }}}
  end

  defp relation_targets(workspace_id, %{
         "tableId" => table_id,
         "fieldId" => field_id,
         "value" => ids
       })
       when is_binary(table_id) and is_binary(field_id) and is_list(ids) do
    with {:ok, table_id} <- Ecto.UUID.cast(table_id),
         {:ok, field_id} <- Ecto.UUID.cast(field_id),
         %{type: :relation} <-
           Repo.get_by(Backend.Tables.Field,
             id: field_id,
             table_id: table_id,
             workspace_id: workspace_id
           ) do
      Enum.filter(ids, &is_binary/1)
    else
      _ -> nil
    end
  end

  defp relation_targets(_workspace_id, _args), do: nil

  defp add_requirement(requirements, nil, _capability), do: requirements
  defp add_requirement(requirements, id, capability), do: [{id, capability} | requirements]
  defp add_requirements(requirements, nil, _capability), do: requirements

  defp add_requirements(requirements, ids, capability) when is_list(ids),
    do: Enum.reduce(ids, requirements, &[{&1, capability} | &2])

  defp workspace_capabilities(user, membership, workspace_id) do
    case owner_mask(membership) do
      0 ->
        binding_mask(principal_bindings(user, membership, workspace_id), fn binding ->
          binding.scope_type == "workspace" and binding.scope_id == workspace_id
        end)

      mask ->
        mask
    end
  end

  defp space_capabilities(user, membership, space) do
    case owner_mask(membership, space) do
      0 -> do_space_capabilities(user, membership, space)
      mask -> mask
    end
  end

  defp do_space_capabilities(user, membership, space) do
    bindings = principal_bindings(user, membership, space.workspace_id)

    space_mask =
      binding_mask(bindings, fn binding ->
        binding.scope_type == "space" and binding.scope_id == space.id
      end)

    personal_mask =
      if space.kind == "personal" and space.owner_user_id == user.id,
        do: Capabilities.personal_owner_mask(),
        else: 0

    personal_mask ||| space_mask
  end

  defp resource_capabilities(user, membership, block) do
    resource_capabilities_with_bindings(user, membership, block) |> elem(0)
  end

  defp resource_capabilities_with_bindings(user, membership, block) do
    resource = authorization_resource(block)
    resources = resource_ancestors(resource)
    boundary = Enum.find_index(resources, &(&1.permission_mode == "restricted"))

    inherited_resources =
      case boundary do
        nil -> resources
        index -> Enum.take(resources, index + 1)
      end

    resource_ids = MapSet.new(inherited_resources, & &1.id)
    restricted? = not is_nil(boundary)

    applicable =
      user
      |> principal_bindings(membership, resource.workspace_id)
      |> Enum.filter(fn binding ->
        resource_binding?(binding, resource.id, resource_ids) or
          (!restricted? and space_binding?(binding, resource.space_id))
      end)

    space = cached_space(resource.space_id)

    personal_mask =
      if space.kind == "personal" and space.owner_user_id == user.id,
        do: Capabilities.personal_owner_mask(),
        else: 0

    mask = owner_mask(membership, space) ||| personal_mask ||| masks(applicable)

    # Capabilities only inherit across an `app -> child` boundary (e.g. an app's owned database)
    # when the user can edit the app; viewing an app never leaks its owned tables. The app's own
    # service user automatically has full access to its owned database.
    case app_ancestor_of(resources) do
      {app, below_app_ids} ->
        if membership.account_type == "app" and own_app?(app.id, user.id) do
          {Capabilities.personal_owner_mask(), applicable}
        else
          {app_mask, _} = resource_capabilities_with_bindings(user, membership, app)

          if Capabilities.includes?(app_mask, :edit_content) do
            {mask, applicable}
          else
            local =
              Enum.filter(
                applicable,
                &(&1.scope_type == "resource" and MapSet.member?(below_app_ids, &1.scope_id))
              )

            {masks(local), local}
          end
        end

      nil ->
        {mask, applicable}
    end
  end

  defp own_app?(app_block_id, user_id) do
    cached({:own_app, app_block_id, user_id}, fn ->
      Repo.exists?(
        from app in Backend.Apps.App,
          where: app.block_id == ^app_block_id and app.id == ^user_id
      )
    end)
  end

  defp resource_binding?(binding, target_id, resource_ids) do
    binding.scope_type == "resource" and MapSet.member?(resource_ids, binding.scope_id) and
      (binding.scope_id == target_id or binding.applies_to_children)
  end

  defp space_binding?(binding, space_id),
    do: binding.scope_type == "space" and binding.scope_id == space_id

  defp can_standalone_conversation?(user, capability, conversation) do
    case membership(user.id, conversation.workspace_id) do
      nil ->
        false

      membership ->
        {mask, _bindings} = standalone_conversation_capabilities(user, membership, conversation)
        Capabilities.includes?(mask, capability)
    end
  end

  defp standalone_conversation_capabilities(user, membership, conversation) do
    applicable =
      user
      |> principal_bindings(membership, conversation.workspace_id)
      |> Enum.filter(fn binding ->
        (binding.scope_type == "resource" and binding.scope_id == conversation.id) or
          (conversation.permission_mode == "inherit" and
             binding.scope_type == "space" and binding.scope_id == conversation.space_id)
      end)

    space = cached_space(conversation.space_id)

    personal_mask =
      if space.kind == "personal" and space.owner_user_id == user.id,
        do: Capabilities.personal_owner_mask(),
        else: 0

    {owner_mask(membership, space) ||| personal_mask ||| masks(applicable), applicable}
  end

  defp serialize_explanation_binding(binding) do
    %{
      id: binding.id,
      roleId: binding.role_id,
      roleName: binding.role.name,
      principalType: binding.principal_type,
      principalId: binding.principal_id,
      scopeType: binding.scope_type,
      scopeId: binding.scope_id
    }
  end

  defp authorization_conversation(%Conversation{
         kind: "message_thread",
         parent_conversation_id: parent_id
       })
       when not is_nil(parent_id),
       do: cached({:conversation, parent_id}, fn -> Repo.get!(Conversation, parent_id) end)

  defp authorization_conversation(conversation), do: conversation

  defp do_authorization_resource(%Block{type: type} = block, _seen) when type in @resource_types,
    do: block

  defp do_authorization_resource(%Block{parent_id: nil} = block, _seen), do: block

  defp do_authorization_resource(%Block{} = block, seen) do
    if MapSet.member?(seen, block.id) do
      block
    else
      case cached_block(block.workspace_id, block.parent_id) do
        nil -> block
        parent -> do_authorization_resource(parent, MapSet.put(seen, block.id))
      end
    end
  end

  @doc false
  def resource_ancestors(resource) do
    cached({:resource_ancestors, resource.id}, fn ->
      resource_ancestors(resource, [], MapSet.new())
    end)
  end

  defp resource_ancestors(nil, acc, _seen), do: Enum.reverse(acc)

  defp resource_ancestors(resource, acc, seen) do
    acc = [resource | acc]

    cond do
      resource.permission_mode == "restricted" ->
        Enum.reverse(acc)

      is_nil(resource.parent_id) or MapSet.member?(seen, resource.id) ->
        Enum.reverse(acc)

      true ->
        parent = cached_block(resource.workspace_id, resource.parent_id)

        next_resource =
          case parent do
            nil -> nil
            %Block{type: type} = value when type in @resource_types -> value
            %Block{} = value -> do_authorization_resource(value, MapSet.put(seen, resource.id))
          end

        if same_content_tree?(resource, next_resource) do
          resource_ancestors(next_resource, acc, MapSet.put(seen, resource.id))
        else
          Enum.reverse(acc)
        end
    end
  end

  defp same_content_tree?(_resource, nil), do: false

  defp same_content_tree?(left, right) do
    left.space_id == right.space_id
  end

  defp cached_space(space_id),
    do: cached({:space, space_id}, fn -> Repo.get!(Space, space_id) end)

  defp cached_block(workspace_id, block_id) do
    cached({:block, workspace_id, block_id}, fn ->
      Repo.get_by(Block, id: block_id, workspace_id: workspace_id)
    end)
  end

  defp principal_bindings(user, membership, workspace_id) do
    key = {:principal_bindings, user.id, workspace_id, membership.account_type}
    cached(key, fn -> load_user(user.id, workspace_id) |> Map.get(key, []) end)
  end

  defp binding_mask(bindings, predicate), do: bindings |> Enum.filter(predicate) |> masks()
  defp masks(bindings), do: Enum.reduce(bindings, 0, &bor(&1.role.capability_mask, &2))

  defp owner_mask(%WorkspaceUser{account_type: "owner"}),
    do: Capabilities.mask(Capabilities.all())

  defp owner_mask(_membership), do: 0

  # Another member's personal Space is theirs alone: owners get only what's shared with them.
  defp owner_mask(%WorkspaceUser{id: id}, %Space{kind: "personal", owner_user_id: owner_id})
       when owner_id != id,
       do: 0

  defp owner_mask(membership, _space), do: owner_mask(membership)

  defp membership(user_id, workspace_id) do
    key = {:membership, user_id, workspace_id}
    cached(key, fn -> load_user(user_id, workspace_id) |> Map.fetch!(key) end)
  end

  # The membership and its bindings together, both cached: a check needs them both.
  defp load_user(user_id, workspace_id) do
    answers = user_caches([user_id], workspace_id) |> Map.fetch!(user_id)

    case Process.get(@cache_key) do
      nil -> :ok
      cache -> Process.put(@cache_key, Map.merge(cache, answers))
    end

    answers
  end

  defp cached(key, fun) do
    case Process.get(@cache_key) do
      nil ->
        fun.()

      cache ->
        case Map.fetch(cache, key) do
          {:ok, value} ->
            value

          :error ->
            value = kept_answer(key, fun)
            # Re-read: `fun` may have cached answers of its own.
            Process.put(@cache_key, Map.put(Process.get(@cache_key) || cache, key, value))
            value
        end
    end
  end

  defp kept_answer(key, fun) do
    with %{} = kept <- Process.get(@kept_key),
         {:ok, value} <- Map.fetch(kept, key),
         true <- counted?(key, value) do
      value
    else
      _ -> fun.()
    end
  end
end
