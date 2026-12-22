defmodule Backend.Agents do
  @moduledoc """
  Agents in a workspace. An agent is a workspace user (`account_type` agent), so it can be
  mentioned, edit pages and get roles like anyone. n doesn't run agents: programs act as them
  through the agent API, authorized with OAuth (`Backend.Agents.OAuth`).

  A session is one conversation with an agent. n writes the people's messages, tells the agent
  through its event log (`Backend.Agents.Delivery`), and the agent writes what it does as
  activities. A session is visible to whoever started it and, when it started on a page, to
  everyone who can view that page.
  """

  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Agents.{Activity, Agent, Delivery, Grant, Session, SessionPage, SessionShare}
  alias Backend.Agents.Streams
  alias Backend.Blocks.Block
  alias Backend.{Authz, Blocks, Events, PageWrites, Permissions, Repo, TextCrdt, Workspaces}
  alias BackendWeb.Endpoint

  @list_limit 100

  # Agents

  @doc "The agents whose page `user` can view, by name."
  def list_agents(user) do
    agents =
      Repo.all(
        from agent in Agent,
          join: agent_user in assoc(agent, :user),
          join: block in assoc(agent, :block),
          where:
            agent.workspace_id == ^user.workspace_id and agent_user.status == "active" and
              block.alive,
          order_by: [asc: fragment("lower(?)", agent_user.name)],
          preload: [user: agent_user, block: block]
      )

    Authz.with_cache(fn -> Enum.filter(agents, &Authz.can?(user, :view, &1.block)) end)
  end

  def get_agent(workspace_id, id) do
    with {:ok, _} <- Ecto.UUID.cast(id),
         %Agent{} = agent <-
           Repo.one(
             from agent in Agent,
               where: agent.workspace_id == ^workspace_id and agent.id == ^id,
               preload: [:user, :block]
           ) do
      {:ok, agent}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  The agent when `user` has `capability` on its page: `view` uses it (starts sessions),
  `edit_content` changes its description and projects, `manage_resource` connects programs.
  """
  def agent_for(user, agent_id, capability) do
    with {:ok, agent} <- get_agent(user.workspace_id, agent_id) do
      cond do
        not agent.block.alive -> {:error, :not_found}
        Authz.can?(user, capability, agent.block) -> {:ok, agent}
        Authz.can?(user, :view, agent.block) -> {:error, :forbidden}
        true -> {:error, :not_found}
      end
    end
  end

  def agent?(user_id) when is_binary(user_id),
    do: Repo.exists?(from a in Agent, where: a.id == ^user_id)

  def agent?(_), do: false

  @doc """
  Makes the agent of a new agent page (`Backend.Operations.Apply`): a workspace user named as the
  page, without access to anything until people share pages with it.
  """
  def create_for_block!(%Block{type: :agent} = block, actor_id) do
    agent_user =
      %WorkspaceUser{workspace_id: block.workspace_id}
      |> WorkspaceUser.registration_changeset(%{
        name: agent_name(block),
        email: "agent-#{Ecto.UUID.generate()}@agents.invalid",
        account_type: "agent",
        source: "manual",
        status: "active",
        joined_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    agent =
      Repo.insert!(%Agent{
        id: agent_user.id,
        workspace_id: block.workspace_id,
        block_id: block.id,
        created_by: actor_id
      })

    append_agent_updated!(agent)
    agent
  end

  @doc "The agent's name follows its page's title."
  def rename_for_block!(%Block{type: :agent} = block) do
    case Repo.get_by(Agent, block_id: block.id) do
      nil ->
        :ok

      agent ->
        name = agent_name(block)

        Repo.update_all(from(u in WorkspaceUser, where: u.id == ^agent.id and u.name != ^name),
          set: [name: name, updated_at: DateTime.utc_now()]
        )
        |> case do
          {0, _} -> :ok
          _ -> append_agent_updated!(agent)
        end
    end
  end

  defp agent_name(%Block{text: text}) do
    case text |> to_string() |> String.trim() do
      "" -> "Untitled agent"
      name -> String.slice(name, 0, 100)
    end
  end

  defp append_agent_updated!(agent) do
    Events.append!(agent.workspace_id, "agent.updated",
      actor_id: agent.id,
      subject_type: "agent",
      subject_id: agent.id,
      data: %{"agentId" => agent.id}
    )
  end

  @doc """
  A new agent page named `name` in `user`'s private space, for the consent page: the agent it
  makes. Optional `access_mode:` (`"shared"`, `"owner_read"`, `"owner_suggest"`, `"owner_edit"`).
  """
  def create_agent(user, name, opts \\ []) do
    access_mode = Keyword.get(opts, :access_mode, "shared")

    unless access_mode in Agent.access_modes() do
      {:error, :invalid_access_mode}
    else
      workspace = Workspaces.get_workspace!(user.workspace_id)
      space = Permissions.ensure_personal_space!(workspace, user.id)
      id = Ecto.UUID.generate()

      operations = [
        %{
          "command" => "set",
          "pointer" => %{"table" => "block", "id" => id},
          "path" => [],
          "args" => %{
            "id" => id,
            "type" => "agent",
            "workspace_id" => workspace.id,
            "space_id" => space.id,
            "parent_id" => nil,
            "alive" => true,
            "children" => [],
            "properties" => %{},
            "textState" => Base.encode64(TextCrdt.put_plain_text(name).text_state)
          }
        },
        %{
          "command" => "sidebarAddPrivatePage",
          "pointer" => %{"table" => "sidebar", "id" => workspace.id},
          "path" => [],
          "args" => %{
            "itemId" => Ecto.UUID.generate(),
            "pageBlockId" => id,
            "rank" => "a#{System.system_time(:millisecond)}"
          }
        }
      ]

      with {:ok, _} <- PageWrites.submit(user, workspace.id, operations, nil),
           %Agent{} = agent <- Repo.get_by(Agent, block_id: id) do
        if access_mode != "shared" do
          Events.transaction(fn ->
            updated =
              agent
              |> Agent.changeset(%{access_mode: access_mode, owner_id: user.id})
              |> Repo.update!()

            append_agent_updated!(updated)
          end)
        end

        get_agent(workspace.id, agent.id)
      else
        _ -> {:error, :forbidden}
      end
    end
  end

  @doc """
  Changes an agent's `description`, `instructions`, or `accessMode` (changing `accessMode`
  requires `:manage_resource`; personal `owner_*` modes always bind `owner_id` to `user.id`).
  """
  def update_agent(user, agent_id, attrs) do
    changing_access? = has_key?(attrs, :accessMode) or has_key?(attrs, :access_mode)
    required_cap = if changing_access?, do: :manage_resource, else: :edit_content

    with {:ok, agent} <- agent_for(user, agent_id, required_cap),
         :ok <- validate_access_mode_change(agent, user, attrs) do
      changes =
        %{}
        |> maybe_put_string(attrs, :description, :description)
        |> maybe_put_string(attrs, :instructions, :instructions)
        |> maybe_put_access_mode(attrs, user)

      Events.transaction(fn ->
        case agent |> Agent.changeset(changes) |> Repo.update() do
          {:ok, updated} ->
            if Agent.personal?(updated) and updated.owner_id do
              # Revoke any active OAuth grants authorized by someone other than the new owner so
              # no teammate's earlier connection can inherit the owner's personal access.
              Repo.update_all(
                from(g in Grant,
                  where:
                    g.agent_id == ^updated.id and is_nil(g.revoked_at) and
                      (is_nil(g.granted_by) or g.granted_by != ^updated.owner_id)
                ),
                set: [revoked_at: DateTime.utc_now()]
              )
            end

            append_agent_updated!(updated)
            updated

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)
      |> case do
        {:ok, _updated} -> get_agent(user.workspace_id, agent.id)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp validate_access_mode_change(agent, user, attrs) do
    requested_mode =
      cond do
        has_key?(attrs, :accessMode) -> value(attrs, :accessMode)
        has_key?(attrs, :access_mode) -> value(attrs, :access_mode)
        true -> nil
      end

    if is_binary(requested_mode) and requested_mode in ~w(owner_read owner_suggest owner_edit) do
      if personal_space_owned_by?(agent.block, user.id) do
        :ok
      else
        {:error, :personal_mode_requires_private_space}
      end
    else
      :ok
    end
  end

  @doc "Whether `block` lives in `user_id`'s private personal space."
  def personal_space_owned_by?(%Block{space_id: space_id}, user_id)
      when is_binary(space_id) and is_binary(user_id) do
    Repo.exists?(
      from s in Backend.Permissions.Space,
        where: s.id == ^space_id and s.kind == "personal" and s.owner_user_id == ^user_id
    )
  end

  def personal_space_owned_by?(_block, _user_id), do: false

  defp maybe_put_string(changes, attrs, key, field) do
    if has_key?(attrs, key),
      do: Map.put(changes, field, to_string(value(attrs, key) || "")),
      else: changes
  end

  defp maybe_put_access_mode(changes, attrs, user) do
    cond do
      has_key?(attrs, :accessMode) ->
        apply_access_mode_change(changes, value(attrs, :accessMode), user)

      has_key?(attrs, :access_mode) ->
        apply_access_mode_change(changes, value(attrs, :access_mode), user)

      true ->
        changes
    end
  end

  defp apply_access_mode_change(changes, "shared", _user) do
    changes |> Map.put(:access_mode, "shared") |> Map.put(:owner_id, nil)
  end

  defp apply_access_mode_change(changes, mode, user) do
    changes |> Map.put(:access_mode, to_string(mode)) |> Map.put(:owner_id, user.id)
  end

  defp has_key?(attrs, key) when is_map(attrs),
    do: Map.has_key?(attrs, key) or Map.has_key?(attrs, Atom.to_string(key))

  @doc """
  Returns the active owner `WorkspaceUser` whose permissions bound a personal agent
  (`owner_read`, `owner_suggest`, `owner_edit`), or `nil` for shared agents or if the owner
  is inactive / no longer manages the agent's page.
  """
  def active_owner(%Agent{access_mode: "shared"}), do: nil
  def active_owner(%Agent{owner_id: nil}), do: nil

  def active_owner(%Agent{} = agent) do
    agent = Repo.preload(agent, :block)

    with %WorkspaceUser{status: "active"} = owner <-
           Repo.get_by(WorkspaceUser, id: agent.owner_id, workspace_id: agent.workspace_id),
         %Block{alive: true} = block <- agent.block,
         true <- personal_space_owned_by?(block, owner.id),
         true <- Authz.can?(owner, :manage_resource, block) do
      owner
    else
      _ -> nil
    end
  end

  @doc "Batch-serializes a list of agents without N+1 running/connection queries."
  def serialize_agents(agents) when is_list(agents) do
    ids = Enum.map(agents, & &1.id)

    running_by_agent =
      if ids == [] do
        %{}
      else
        Repo.all(
          from s in Session,
            where: s.agent_id in ^ids and s.state in ["pending", "running", "waiting"],
            group_by: s.agent_id,
            select: {s.agent_id, count(s.id)}
        )
        |> Map.new()
      end

    connected_grants =
      if ids == [] do
        MapSet.new()
      else
        Repo.all(
          from g in Grant,
            where: g.agent_id in ^ids and is_nil(g.revoked_at) and is_nil(g.code_hash),
            distinct: true,
            select: g.agent_id
        )
        |> MapSet.new()
      end

    owner_ids = agents |> Enum.map(& &1.owner_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    owners_by_id =
      if owner_ids == [] do
        %{}
      else
        Repo.all(from u in WorkspaceUser, where: u.id in ^owner_ids, select: {u.id, u.name})
        |> Map.new()
      end

    Enum.map(agents, fn agent ->
      serialize_agent(agent,
        running: Map.get(running_by_agent, agent.id, 0),
        has_connections: MapSet.member?(connected_grants, agent.id),
        owner_name: agent.owner_id && Map.get(owners_by_id, agent.owner_id)
      )
    end)
  end

  def serialize_agent(%Agent{} = agent, opts \\ []) do
    running =
      Keyword.get_lazy(opts, :running, fn ->
        Repo.aggregate(
          from(s in Session,
            where: s.agent_id == ^agent.id and s.state in ["pending", "running", "waiting"]
          ),
          :count
        )
      end)

    has_connections =
      Keyword.get_lazy(opts, :has_connections, fn ->
        Repo.exists?(
          from g in Grant,
            where: g.agent_id == ^agent.id and is_nil(g.revoked_at) and is_nil(g.code_hash)
        )
      end)

    owner_name =
      Keyword.get_lazy(opts, :owner_name, fn ->
        case agent.owner_id && Repo.get(WorkspaceUser, agent.owner_id) do
          %WorkspaceUser{name: name} -> name
          _ -> nil
        end
      end)

    %{
      id: agent.id,
      blockId: agent.block_id,
      name: agent.user.name,
      description: agent.description,
      instructions: agent.instructions || "",
      accessMode: agent.access_mode || "shared",
      ownerId: agent.owner_id,
      ownerName: owner_name,
      online: agent.connected_at != nil,
      hasConnections: has_connections,
      running: running
    }
  end

  @doc """
  What the agent reaches on its own: the pages, tables, spaces and workspace shared with it
  (directly or via groups), as far as `user` can see them. Batch-loaded without N+1 queries.
  """
  def agent_access(user, agent_id) do
    with {:ok, agent} <- agent_for(user, agent_id, :view) do
      can_manage = Authz.can?(user, :manage_resource, agent.block)
      group_ids = user_group_ids(agent.user)

      groups =
        if group_ids == [] do
          []
        else
          Repo.all(
            from g in Backend.Permissions.Group,
              where: g.workspace_id == ^user.workspace_id and g.id in ^group_ids,
              order_by: [asc: fragment("lower(?)", g.name)]
          )
        end

      group_names = Map.new(groups, &{&1.id, &1.name})

      bindings =
        Repo.all(
          from b in Backend.Permissions.RoleBinding,
            where:
              b.workspace_id == ^user.workspace_id and
                ((b.principal_type == "user" and b.principal_id == ^agent.id) or
                   (b.principal_type == "group" and b.principal_id in ^group_ids)),
            order_by: [asc: b.inserted_at],
            preload: [:role]
        )

      resource_ids =
        for b <- bindings, b.scope_type == "resource", uniq: true, do: b.scope_id

      space_ids =
        for b <- bindings, b.scope_type == "space", uniq: true, do: b.scope_id

      blocks_by_id =
        if resource_ids == [] do
          %{}
        else
          Repo.all(from b in Block, where: b.id in ^resource_ids and b.alive == true)
          |> Map.new(&{&1.id, &1})
        end

      spaces_by_id =
        if space_ids == [] do
          %{}
        else
          Repo.all(from s in Backend.Permissions.Space, where: s.id in ^space_ids)
          |> Map.new(&{&1.id, &1})
        end

      workspace = Workspaces.get_workspace!(user.workspace_id)

      entries =
        Authz.with_cache(fn ->
          Enum.flat_map(bindings, fn binding ->
            direct? = binding.principal_type == "user" and binding.principal_id == agent.id
            via_group = if direct?, do: nil, else: Map.get(group_names, binding.principal_id)

            case binding.scope_type do
              "resource" ->
                case Map.get(blocks_by_id, binding.scope_id) do
                  %Block{} = block ->
                    if Authz.can?(user, :view, block) do
                      [
                        %{
                          bindingId: binding.id,
                          type: if(block.type == :table, do: "table", else: "page"),
                          id: block.id,
                          title: block.text,
                          role: binding.role.name,
                          roleId: binding.role_id,
                          direct: direct?,
                          viaGroup: via_group,
                          canRevoke:
                            direct? and can_manage and
                              (Authz.can?(user, :share_resource, block) or
                                 Authz.can?(user, :manage_resource_permissions, block))
                        }
                      ]
                    else
                      []
                    end

                  nil ->
                    []
                end

              "space" ->
                case Map.get(spaces_by_id, binding.scope_id) do
                  %Backend.Permissions.Space{} = space ->
                    if Authz.can?(user, :view, space) do
                      [
                        %{
                          bindingId: binding.id,
                          type: "space",
                          id: space.id,
                          title: space.name,
                          role: binding.role.name,
                          roleId: binding.role_id,
                          direct: direct?,
                          viaGroup: via_group,
                          canRevoke:
                            direct? and can_manage and
                              Authz.can?(user, :manage_space_roles, space)
                        }
                      ]
                    else
                      []
                    end

                  nil ->
                    []
                end

              "workspace" ->
                [
                  %{
                    bindingId: binding.id,
                    type: "workspace",
                    id: workspace.id,
                    title: workspace.name,
                    role: binding.role.name,
                    roleId: binding.role_id,
                    direct: direct?,
                    viaGroup: via_group,
                    canRevoke: false
                  }
                ]

              _ ->
                []
            end
          end)
        end)

      serialized_groups =
        Enum.map(groups, fn g ->
          %{
            id: g.id,
            name: g.name,
            canRemove: can_manage and Authz.can?(user, :manage_groups, workspace)
          }
        end)

      owner_name =
        case agent.owner_id && Repo.get(WorkspaceUser, agent.owner_id) do
          %WorkspaceUser{name: name} -> name
          _ -> nil
        end

      {:ok,
       %{
         access: entries,
         groups: serialized_groups,
         accessMode: agent.access_mode || "shared",
         ownerId: agent.owner_id,
         ownerName: owner_name,
         inPersonalSpace: personal_space_owned_by?(agent.block, user.id)
       }}
    end
  end

  @doc """
  Grants a shared agent access to a resource/space (via role binding) or adds it to a group.
  """
  def grant_agent_access(user, agent_id, params) do
    with {:ok, agent} <- agent_for(user, agent_id, :manage_resource) do
      workspace = Workspaces.get_workspace!(user.workspace_id)

      result =
        cond do
          is_binary(params["groupId"]) and params["groupId"] != "" ->
            case Repo.get_by(Backend.Permissions.Group,
                   id: params["groupId"],
                   workspace_id: workspace.id
                 ) do
              nil -> {:error, :not_found}
              group -> Permissions.add_group_member(user, group, agent.id)
            end

          params["scopeType"] in ["resource", "space"] and is_binary(params["scopeId"]) ->
            role_id =
              params["roleId"] ||
                default_role_id(workspace.id, params["role"] || "viewer")

            if is_nil(role_id) do
              {:error, :invalid_role}
            else
              Permissions.create_binding(user, workspace, %{
                principalType: "user",
                principalId: agent.id,
                roleId: role_id,
                scopeType: params["scopeType"],
                scopeId: params["scopeId"]
              })
            end

          true ->
            {:error, :invalid_access}
        end

      case result do
        {:ok, _} -> agent_access(user, agent.id)
        error -> error
      end
    end
  end

  @doc "Revokes a direct role binding or group membership from an agent."
  def revoke_agent_access(user, agent_id, params) do
    with {:ok, agent} <- agent_for(user, agent_id, :manage_resource) do
      workspace = Workspaces.get_workspace!(user.workspace_id)

      result =
        cond do
          is_binary(params["groupId"]) and params["groupId"] != "" ->
            case Repo.get_by(Backend.Permissions.Group,
                   id: params["groupId"],
                   workspace_id: workspace.id
                 ) do
              nil -> {:error, :not_found}
              group -> Permissions.remove_group_member(user, group, agent.id)
            end

          is_binary(params["bindingId"]) and params["bindingId"] != "" ->
            case Repo.get_by(Backend.Permissions.RoleBinding,
                   id: params["bindingId"],
                   workspace_id: workspace.id,
                   principal_type: "user",
                   principal_id: agent.id
                 ) do
              nil -> {:error, :not_found}
              binding -> Permissions.delete_binding(user, binding)
            end

          true ->
            {:error, :invalid_access}
        end

      case result do
        {:ok, _} -> agent_access(user, agent.id)
        :ok -> agent_access(user, agent.id)
        error -> error
      end
    end
  end

  defp default_role_id(workspace_id, seed_key) when seed_key in ["viewer", "editor"] do
    case Repo.get_by(Backend.Permissions.Role, workspace_id: workspace_id, seed_key: seed_key) do
      %{id: id} -> id
      nil -> nil
    end
  end

  defp default_role_id(_workspace_id, _), do: nil

  # Sessions

  def get_session(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(Session, id)
      :error -> nil
    end
  end

  # Who may do what with a session

  @levels %{view: 1, interact: 2, full: 3, owner: 4}

  @doc """
  What `user` may do with `session`: `:owner` (who started it: everything, and sharing it),
  `:full` (send messages, answer approvals, stop, move), `:interact` (send messages that wait for
  the owner), `:view`, or `nil`. From the session's shares; for a team session not on a page, the
  agent's page: who can view it has `full`; for a team session on a page, the page: who can edit
  it has `full`, who can view it `view`. A private one only from its shares.
  """
  def session_access(user, %Session{} = session) do
    cond do
      user.workspace_id != session.workspace_id -> nil
      session.started_by == user.id -> :owner
      team_level(user, session) -> :full
      true -> Enum.max_by([shared_level(user, session), page_level(user, session)], &level/1)
    end
  end

  defp team_level(user, %Session{visibility: "team", page_id: nil} = session),
    do: uses_agent?(user, session)

  defp team_level(_user, _session), do: false

  defp level(nil), do: 0
  defp level(access), do: Map.fetch!(@levels, access)

  @doc "Whether `user` has at least `wanted` on `session`."
  def session_access?(user, session, wanted),
    do: level(session_access(user, session)) >= level(wanted)

  defp shared_level(user, session) do
    groups = user_group_ids(user)

    Repo.all(
      from share in SessionShare,
        where:
          share.session_id == ^session.id and
            ((share.principal_type == "user" and share.principal_id == ^user.id) or
               (share.principal_type == "group" and share.principal_id in ^groups)),
        select: share.level
    )
    |> Enum.map(&String.to_existing_atom/1)
    |> Enum.max_by(&level/1, fn -> nil end)
  end

  defp page_level(_user, %Session{page_id: nil}), do: nil
  defp page_level(_user, %Session{visibility: "private"}), do: nil

  defp page_level(user, session) do
    case Repo.get(Block, session.page_id) do
      %Block{alive: true} = page ->
        cond do
          Authz.can?(user, :edit_content, page) -> :full
          Authz.can?(user, :view, page) -> :view
          true -> nil
        end

      _ ->
        nil
    end
  end

  defp user_group_ids(user) do
    Repo.all(
      from m in Backend.Permissions.GroupMembership,
        where: m.user_id == ^user.id and m.workspace_id == ^user.workspace_id,
        select: m.group_id
    )
  end

  # Sending messages and answering approvals uses the agent: that takes viewing its page too.
  defp uses_agent?(user, session) do
    case agent_block(session.agent_id) do
      %Block{} = block -> Authz.can?(user, :view, block)
      nil -> false
    end
  end

  @doc "The agent's page, while it isn't deleted."
  def agent_block(agent_id) do
    case Repo.get(Agent, agent_id) |> Repo.preload(:block) do
      %Agent{block: %Block{alive: true} = block} -> block
      _ -> nil
    end
  end

  def visible?(user, %Session{} = session), do: session_access(user, session) != nil

  def fetch_visible_session(user, id) do
    case get_session(id) do
      %Session{} = session ->
        if visible?(user, session), do: {:ok, session}, else: {:error, :not_found}

      nil ->
        {:error, :not_found}
    end
  end

  # The session if `user` has `wanted` on it, `forbidden` if they only see it.
  defp session_for(user, id, wanted, opts \\ []) do
    with {:ok, session} <- fetch_visible_session(user, id) do
      cond do
        not session_access?(user, session, wanted) -> {:error, :forbidden}
        opts[:use] && not uses_agent?(user, session) -> {:error, :forbidden}
        true -> {:ok, session}
      end
    end
  end

  @doc "The users and groups a session could be for, as ids: those it's shared with."
  def share_user_ids(%Session{} = session) do
    shares = Repo.all(from s in SessionShare, where: s.session_id == ^session.id)
    users = for %{principal_type: "user", principal_id: id} <- shares, do: id
    groups = for %{principal_type: "group", principal_id: id} <- shares, do: id

    members =
      if groups == [],
        do: [],
        else:
          Repo.all(
            from m in Backend.Permissions.GroupMembership,
              where: m.group_id in ^groups,
              select: m.user_id
          )

    Enum.uniq(users ++ members)
  end

  @doc "The sessions `user` can see, newest first; `agent_id:` or `page_id:` narrow them."
  def list_sessions(user, opts \\ []) do
    groups = user_group_ids(user)

    shared =
      from share in SessionShare,
        where:
          (share.principal_type == "user" and share.principal_id == ^user.id) or
            (share.principal_type == "group" and share.principal_id in ^groups),
        select: share.session_id

    query =
      from session in Session,
        where:
          session.workspace_id == ^user.workspace_id and
            (session.started_by == ^user.id or session.visibility == "team" or
               session.id in subquery(shared)),
        order_by: [desc: session.updated_at],
        limit: @list_limit

    query =
      case opts[:agent_id] do
        nil -> query
        id -> where(query, [session], session.agent_id == ^id)
      end

    query =
      case opts[:page_id] do
        nil -> query
        id -> where(query, [session], session.page_id == ^id)
      end

    Authz.with_cache(fn -> query |> Repo.all() |> Enum.filter(&visible?(user, &1)) end)
  end

  # Sharing

  @doc """
  Whom the session is shared with, for those who can see it; its owner also gets the people and
  groups it could be shared with.
  """
  def session_shares(user, session_id) do
    with {:ok, session} <- fetch_visible_session(user, session_id) do
      shares =
        Repo.all(
          from s in SessionShare, where: s.session_id == ^session.id, order_by: s.inserted_at
        )

      owner? = session.started_by == user.id

      {:ok,
       %{
         shares: Enum.map(shares, &serialize_share/1),
         canShare: owner?,
         members: if(owner?, do: share_members(user), else: []),
         groups: if(owner?, do: share_groups(user), else: [])
       }}
    end
  end

  @doc """
  The owner makes the session `team` (everyone who can see the agent) or `private`. One on a page
  follows the page instead.
  """
  def set_visibility(user, session_id, visibility) do
    with {:ok, session} <- session_for(user, session_id, :owner),
         true <- visibility in Session.visibilities() || {:error, :invalid_visibility} do
      Delivery.transaction(fn ->
        update_session!(session, %{visibility: visibility}, user.id)
      end)

      session_shares(user, session.id)
    end
  end

  @doc "The owner shares the session with a user or group at `level` (`view`, `interact`, `full`)."
  def share_session(user, session_id, attrs) do
    type = value(attrs, :principalType)
    level = value(attrs, :level)

    with {:ok, session} <- session_for(user, session_id, :owner),
         true <- level in SessionShare.levels() || {:error, :invalid_level},
         {:ok, principal_id} <- share_principal(user, type, value(attrs, :principalId)) do
      Delivery.transaction(fn ->
        Repo.insert!(
          %SessionShare{
            session_id: session.id,
            principal_type: type,
            principal_id: principal_id,
            level: level,
            created_by: user.id
          },
          on_conflict: {:replace, [:level, :updated_at]},
          conflict_target: [:session_id, :principal_type, :principal_id]
        )

        append_session_event!(session, user.id, %{"sharingChanged" => true})
      end)

      session_shares(user, session.id)
    end
  end

  def unshare_session(user, session_id, share_id) do
    with {:ok, session} <- session_for(user, session_id, :owner),
         {:ok, share_id} <- cast_id(share_id),
         %SessionShare{} = share <-
           Repo.get_by(SessionShare, id: share_id, session_id: session.id) do
      Delivery.transaction(fn ->
        Repo.delete!(share)
        append_session_event!(session, user.id, %{"sharingChanged" => true})
      end)

      session_shares(user, session.id)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  # People can be shared with, agents can't.
  defp share_principal(user, "user", id) do
    with {:ok, id} <- cast_id(id),
         true <-
           Repo.exists?(
             from u in WorkspaceUser,
               where:
                 u.id == ^id and u.workspace_id == ^user.workspace_id and u.status == "active" and
                   u.account_type in ["owner", "member", "guest"]
           ) do
      {:ok, id}
    else
      _ -> {:error, :not_found}
    end
  end

  defp share_principal(user, "group", id) do
    with {:ok, id} <- cast_id(id),
         true <-
           Repo.exists?(
             from g in Backend.Permissions.Group,
               where: g.id == ^id and g.workspace_id == ^user.workspace_id
           ) do
      {:ok, id}
    else
      _ -> {:error, :not_found}
    end
  end

  defp share_principal(_user, _type, _id), do: {:error, :invalid_principal}

  defp share_members(user) do
    Repo.all(
      from u in WorkspaceUser,
        where:
          u.workspace_id == ^user.workspace_id and u.status == "active" and u.id != ^user.id and
            u.account_type in ["owner", "member", "guest"],
        order_by: [asc: fragment("lower(?)", u.name)],
        select: %{id: u.id, name: u.name}
    )
  end

  defp share_groups(user) do
    Repo.all(
      from g in Backend.Permissions.Group,
        where: g.workspace_id == ^user.workspace_id,
        order_by: [asc: fragment("lower(?)", g.name)],
        select: %{id: g.id, name: g.name}
    )
  end

  defp serialize_share(share) do
    name =
      case share.principal_type do
        "user" ->
          Repo.one(from u in WorkspaceUser, where: u.id == ^share.principal_id, select: u.name)

        "group" ->
          Repo.one(
            from g in Backend.Permissions.Group,
              where: g.id == ^share.principal_id,
              select: g.name
          )
      end

    %{
      id: share.id,
      principalType: share.principal_type,
      principalId: share.principal_id,
      name: name,
      level: share.level
    }
  end

  @doc """
  Starts a session with `agent_id` and `prompt` as the first message. About a page: `pageId`,
  the blocks the person pointed at (`blockIds`), and `mode`: `suggest` (the default) gives the
  session a branch of the page for the agent to change, which takes editing the page; `direct`
  has it change the page itself. `projectId` picks the project, `nil` none; without it the
  session works in the agent's default. The session is `pending` until the agent takes the
  message, also while it is offline.
  """
  def start_session(user, agent_id, attrs) do
    prompt = value(attrs, :prompt) |> to_string() |> String.trim()
    visibility = value(attrs, :visibility) || "team"
    mode = value(attrs, :mode) || "suggest"

    with {:ok, agent} <- agent_for(user, agent_id, :view),
         true <- visibility in Session.visibilities() || {:error, :invalid_visibility},
         true <- mode in Session.modes() || {:error, :invalid_mode},
         false <- prompt == "" && {:error, :empty_prompt},
         {:ok, page} <- visible_page(user, value(attrs, :pageId)),
         {:ok, block_ids} <- page_blocks(page, value(attrs, :blockIds)),
         true <-
           (mode == "direct" or page == nil or Authz.can?(user, :edit_content, page)) ||
             {:error, :forbidden} do
      Delivery.transaction(fn ->
        create_session!(user, agent, page, block_ids, prompt, visibility, mode)
      end)
    end
  end

  # One on a page follows the page: those who can see it see the session.
  defp create_session!(user, agent, page, block_ids, prompt, visibility, mode) do
    suggest? = page != nil and mode == "suggest"
    branch = if suggest?, do: suggestion_branch!(user, agent.id, page, prompt)

    session =
      Repo.insert!(%Session{
        workspace_id: user.workspace_id,
        agent_id: agent.id,
        started_by: user.id,
        page_id: page && page.id,
        block_ids: block_ids,
        mode: if(suggest?, do: "suggest", else: "direct"),
        branch_id: branch && branch.id,
        title: title_from(prompt),
        state: "pending",
        visibility: visibility
      })

    if page do
      grant_page!(
        session,
        page.id,
        if(suggest?, do: "view", else: page_level_for(user, page)),
        user
      )

      if branch, do: grant_page!(session, branch.branch_page_id, "edit", user)
    end

    message = add_message!(session, user, prompt)
    append_session_event!(session, user.id)

    append_agent_event!(session, "session.created", %{
      "message" => serialize_activity(message),
      "text" => prompt_text(session, message)
    })

    session
  end

  @doc """
  Sends a message to the session's agent. `mode` `steer` asks it to stop the turn and take this
  message, `queue` to take it after the turn. It waits (`pending`) until the agent takes it. One
  from someone who may only interact is `held` until the owner approves it.
  """
  def send_message(user, session_id, text, mode) do
    text = text |> to_string() |> String.trim()
    mode = if mode == "steer", do: "steer", else: "queue"

    with {:ok, session} <- session_for(user, session_id, :interact, use: true),
         false <- text == "" do
      held? = not session_access?(user, session, :full)

      {:ok, _} =
        Delivery.transaction(fn ->
          session = lock_session!(session.id)

          if held? do
            add_message!(session, user, text, "held", %{"mode" => mode})
          else
            message = add_message!(session, user, text)
            prompt_agent!(session, message, mode)
          end
        end)

      :ok
    else
      true -> {:error, :empty_prompt}
      error -> error
    end
  end

  @doc "The owner lets a held message go to the agent (`approve` true), or cancels it."
  def review_message(user, session_id, activity_id, approve) do
    with {:ok, session} <- session_for(user, session_id, :owner, use: approve == true),
         {:ok, activity_id} <- cast_id(activity_id) do
      Delivery.transaction(fn ->
        session = lock_session!(session.id)

        case Repo.get_by(Activity, id: activity_id, session_id: session.id) do
          %Activity{kind: "user_message", status: "held"} = message when approve == true ->
            message =
              put_activity!(session, %{
                message
                | status: "pending",
                  data: Map.put(message.data, "approvedBy", user.name)
              })

            prompt_agent!(session, message, message.data["mode"] || "queue")
            :ok

          %Activity{kind: "user_message", status: "held"} = message ->
            put_activity!(session, %{message | status: "cancelled"})
            :ok

          %Activity{} ->
            Repo.rollback(:not_held)

          nil ->
            Repo.rollback(:not_found)
        end
      end)
      |> case do
        {:ok, :ok} -> :ok
        error -> error
      end
    end
  end

  defp prompt_agent!(session, message, mode) do
    session = reopen!(session, message)
    {session, message} = reopen_branch!(session, message)

    append_agent_event!(session, "session.prompted", %{
      "message" => serialize_activity(message),
      "text" => prompt_text(session, message),
      "mode" => mode
    })
  end

  # A person's message, waiting for the agent to take it (or, `held`, for the owner): last of the
  # timeline until then.
  defp add_message!(session, user, text, status \\ "pending", data \\ %{}) do
    put_activity!(session, %Activity{
      id: Ecto.UUID.generate(),
      session_id: session.id,
      position: next_position(session),
      turn: 0,
      kind: "user_message",
      status: status,
      data:
        Map.merge(data, %{"text" => text, "author" => %{"id" => user.id, "name" => user.name}})
    })
  end

  # What a session lets its agent reach (`Backend.Agents.SessionPage`)

  defp page_level_for(user, page),
    do: if(Authz.can?(user, :edit_content, page), do: "edit", else: "view")

  # A grant only ever raises: `edit` stays `edit`.
  defp grant_page!(session, page_id, level, user) do
    now = DateTime.utc_now()

    Repo.insert!(
      %SessionPage{
        session_id: session.id,
        page_id: page_id,
        level: level,
        granted_by: user.id,
        inserted_at: now,
        updated_at: now
      },
      on_conflict:
        if(level == "edit",
          do: [set: [level: "edit", granted_by: user.id, updated_at: now]],
          else: :nothing
        ),
      conflict_target: [:session_id, :page_id]
    )
  end

  @doc """
  Whether the session lets its agent do `capability` (`:view`, `:edit_content`) with `block`: its
  page (the nearest, or itself) was granted at that level, by someone who still may.
  """
  def granted?(nil, _block, _capability), do: false

  def granted?(%Session{} = session, %Block{} = block, capability) do
    with [page_id] <- Blocks.containing_page_ids(block.workspace_id, [block.id]),
         %SessionPage{} = grant <-
           Repo.get_by(SessionPage, session_id: session.id, page_id: page_id),
         true <- capability == :view or grant.level == "edit",
         %WorkspaceUser{} = granter <- Repo.get(WorkspaceUser, grant.granted_by),
         %Block{alive: true} = page <- Repo.get(Block, page_id) do
      Authz.can?(granter, capability, page)
    else
      _ -> false
    end
  end

  @doc "The pages the session lets its agent read, while those who granted them still can."
  def granted_pages(nil), do: []

  def granted_pages(%Session{} = session) do
    Repo.all(
      from g in SessionPage,
        join: b in Block,
        on: b.id == g.page_id and b.alive,
        where: g.session_id == ^session.id,
        select: {g.granted_by, b}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {granter_id, pages} ->
      case Repo.get(WorkspaceUser, granter_id) do
        nil -> []
        granter -> Authz.filter_viewable_blocks(pages, granter)
      end
    end)
  end

  @doc """
  The agent asks `person`, whose turn it is, to let it read `page` in the session: an approval only
  they answer (`respond/4`). `shared` tells them others see the session too.
  """
  def request_access(%Session{} = session, %WorkspaceUser{} = person, %Block{} = page) do
    agent = Repo.get!(WorkspaceUser, session.agent_id)

    Delivery.transaction(fn ->
      session = lock_session!(session.id)

      shared =
        session.visibility == "team" or session.page_id != nil or
          Repo.exists?(from s in SessionShare, where: s.session_id == ^session.id)

      activity =
        put_activity!(session, %Activity{
          id: Ecto.UUID.generate(),
          session_id: session.id,
          position: next_position(session),
          turn: session.turn,
          kind: "approval",
          status: "waiting",
          data: %{
            "title" => "read “#{page.text}”",
            "access" => %{"pageId" => page.id, "title" => page.text},
            "for" => %{"id" => person.id, "name" => person.name},
            "agentName" => agent.name,
            "shared" => shared,
            "options" => [
              %{"optionId" => "allow", "name" => "Allow", "kind" => "allow_once"},
              %{"optionId" => "reject", "name" => "Decline", "kind" => "reject_once"}
            ]
          }
        })

      settle_state!(session, activity)
      activity
    end)
  end

  # The answer reaches the agent as a message from whoever answered.
  defp access_answered!(session, user, %{"pageId" => page_id, "title" => title}, allowed?) do
    page = Repo.get(Block, page_id)
    allowed? = allowed? and page != nil and page.alive and Authz.can?(user, :view, page)
    if allowed?, do: grant_page!(session, page_id, "view", user)
    agent = Repo.get!(WorkspaceUser, session.agent_id)

    text =
      if allowed?,
        do: "Let #{agent.name} read “#{title}”.",
        else: "Didn't let #{agent.name} read “#{title}”."

    message =
      add_message!(session, user, text, "pending", %{
        "access" => %{"pageId" => page_id, "allowed" => allowed?}
      })

    prompt_agent!(session, message, "queue")
  end

  # Suggestions

  defp suggestion_branch!(user, agent_id, page, prompt) do
    name = Repo.get!(WorkspaceUser, agent_id).name
    Backend.Branches.create!(user, page, "#{name}: #{title_from(prompt)}", "agent")
  end

  # A message to a suggesting session whose suggestions were merged or discarded gets a new branch
  # of the page, from the page as it is now; the message tells the agent.
  defp reopen_branch!(%Session{mode: "suggest", page_id: page_id} = session, message)
       when page_id != nil do
    branch = session.branch_id && Repo.get(Backend.Branches.Branch, session.branch_id)
    page = Repo.get(Block, page_id)

    if (branch && branch.status == "open") || page == nil || not page.alive do
      {session, message}
    else
      user =
        Repo.get!(WorkspaceUser, get_in(message.data, ["author", "id"]) || session.started_by)

      branch = suggestion_branch!(user, session.agent_id, page, message.data["text"])
      session = update_session!(session, %{branch_id: branch.id, suggested: false}, user.id)
      grant_page!(session, branch.branch_page_id, "edit", user)

      message =
        put_activity!(session, %{
          message
          | data: Map.put(message.data, "branchPageId", branch.branch_page_id)
        })

      {session, message}
    end
  end

  defp reopen_branch!(session, message), do: {session, message}

  @doc """
  A branch a session suggests on was merged or discarded: those who see the session hear of it.
  """
  def branch_reviewed(%Backend.Branches.Branch{kind: "agent"} = branch) do
    Delivery.transaction(fn ->
      for session <- Repo.all(from s in Session, where: s.branch_id == ^branch.id) do
        append_session_event!(session, branch.created_by)
      end
    end)

    :ok
  end

  def branch_reviewed(_branch), do: :ok

  @doc "The session's branch while the agent may change it, for its tools."
  def open_branch(%Session{mode: "suggest", branch_id: id}) when id != nil do
    case Repo.get(Backend.Branches.Branch, id) do
      %{status: "open"} = branch -> branch
      _ -> nil
    end
  end

  def open_branch(_session), do: nil

  @doc "The agent changed the session's branch: there is something to review."
  def suggested!(%Session{} = session) do
    {count, _} =
      Repo.update_all(from(s in Session, where: s.id == ^session.id and not s.suggested),
        set: [suggested: true]
      )

    if count == 1 do
      Delivery.transaction(fn -> append_session_event!(session, session.agent_id) end)
    end

    :ok
  end

  @doc """
  Removes a message before the agent takes it, queued or held: its author can, and whoever has
  full access to the session. A message the agent took already stays (`already_taken`).
  """
  def remove_message(user, session_id, activity_id) do
    with {:ok, session} <- fetch_visible_session(user, session_id),
         {:ok, activity_id} <- cast_id(activity_id) do
      Delivery.transaction(fn ->
        session = lock_session!(session.id)

        case Repo.get_by(Activity, id: activity_id, session_id: session.id, kind: "user_message") do
          nil ->
            Repo.rollback(:not_found)

          message ->
            cond do
              get_in(message.data, ["author", "id"]) != user.id and
                  not session_access?(user, session, :full) ->
                Repo.rollback(:forbidden)

              message.status not in ["pending", "held"] ->
                Repo.rollback(:already_taken)

              true ->
                put_activity!(session, %{message | status: "cancelled"})
            end
        end
      end)
      |> case do
        {:ok, _} -> :ok
        error -> error
      end
    end
  end

  @doc """
  Answers an approval the agent asked for with one of its options. Only the person whose turn it
  is answers (for a session no one wrote in yet, whoever has full access): the agent acts for
  them. Asking to read a page (`request_access/3`) is answered here too: allowing it lets the agent
  read the page in this session, and either way the agent gets a message.
  """
  def respond(user, session_id, activity_id, option_id) do
    with {:ok, session} <- session_for(user, session_id, :interact, use: true),
         {:ok, activity_id} <- cast_id(activity_id) do
      Delivery.transaction(fn ->
        session = lock_session!(session.id)

        with %Activity{kind: "approval", status: "waiting"} = activity <-
               Repo.get_by(Activity, id: activity_id, session_id: session.id),
             true <- Enum.any?(activity.data["options"] || [], &(&1["optionId"] == option_id)),
             true <- answers?(user, session, activity) || :forbidden do
          activity =
            put_activity!(session, %{
              activity
              | status: "completed",
                data:
                  Map.merge(activity.data, %{"selected" => option_id, "answeredBy" => user.name})
            })

          session = settle_state!(session)

          case activity.data do
            %{"access" => access} -> access_answered!(session, user, access, option_id == "allow")
            _ -> :ok
          end

          if !activity.data["access"] do
            append_agent_event!(session, "approval.answered", %{
              "activityId" => activity.id,
              "optionId" => option_id,
              "answeredBy" => %{"id" => user.id, "name" => user.name}
            })
          end

          :ok
        else
          %Activity{} -> Repo.rollback(:not_waiting)
          false -> Repo.rollback(:invalid_option)
          :forbidden -> Repo.rollback(:forbidden)
          nil -> Repo.rollback(:not_found)
        end
      end)
      |> case do
        {:ok, :ok} -> :ok
        error -> error
      end
    end
  end

  # Who answers an approval: whom it asks (an access request), else the turn's person.
  defp answers?(user, session, activity) do
    person_id =
      get_in(activity.data, ["for", "id"]) ||
        case turn_prompter(session) do
          %WorkspaceUser{id: id} -> id
          nil -> nil
        end

    if person_id, do: person_id == user.id, else: session_access?(user, session, :full)
  end

  @doc """
  Asks the agent to stop: the messages waiting are cancelled. A session the agent never took is
  over at once.
  """
  def stop(user, session_id) do
    with {:ok, session} <- session_for(user, session_id, :full) do
      {:ok, _} =
        Delivery.transaction(fn ->
          session = lock_session!(session.id)

          for message <-
                Repo.all(
                  from a in Activity,
                    where:
                      a.session_id == ^session.id and a.kind == "user_message" and
                        a.status in ["pending", "held"]
                ),
              do: put_activity!(session, %{message | status: "cancelled"})

          if session.state == "pending",
            do: update_session!(session, %{state: "idle"}, user.id)

          append_agent_event!(session, "session.stopped", %{})
        end)

      :ok
    end
  end

  @doc """
  Marks the session finished: the messages waiting are cancelled and the agent's turn stops, the
  agent lets the session go, what the session let it reach ends, and a suggestion no one merged is
  discarded (when `user` may change the copy). It leaves the lists; a message reopens it (`prompt_agent!/3`).
  """
  def finish(user, session_id) do
    with {:ok, session} <- session_for(user, session_id, :full) do
      {:ok, _} =
        Delivery.transaction(fn ->
          session = lock_session!(session.id)
          if session.finished_at, do: session, else: finish!(session, user)
        end)

      :ok
    end
  end

  defp finish!(session, user) do
    for activity <-
          Repo.all(
            from a in Activity,
              where:
                a.session_id == ^session.id and
                  ((a.kind == "user_message" and a.status in ["pending", "held"]) or
                     (a.kind != "user_message" and a.status in ["running", "waiting"]))
          ),
        do: put_activity!(session, %{activity | status: "cancelled"})

    Repo.delete_all(from g in SessionPage, where: g.session_id == ^session.id)

    # Discarded by who may: else it stays to review from the page's branches.
    with %{} = branch <- open_branch(session),
         %Block{} = copy <- Repo.get(Block, branch.branch_page_id),
         true <- Authz.can?(user, :edit_content, copy) do
      {:ok, _} = Backend.Branches.close(user, branch)
    end

    session =
      update_session!(
        session,
        %{
          finished_at: DateTime.utc_now(),
          finished_by: user.id,
          state:
            if(session.state in ["pending", "running", "waiting"],
              do: "idle",
              else: session.state
            )
        },
        user.id
      )

    append_agent_event!(session, "session.finished", %{})
  end

  # A message to a finished session reopens it: as when it started, its page again.
  defp reopen!(%Session{finished_at: nil} = session, _message), do: session

  defp reopen!(session, message) do
    user = Repo.get!(WorkspaceUser, get_in(message.data, ["author", "id"]) || session.started_by)
    session = update_session!(session, %{finished_at: nil, finished_by: nil}, user.id)

    case session.page_id && Repo.get(Block, session.page_id) do
      %Block{alive: true} = page ->
        level = if session.mode == "suggest", do: "view", else: page_level_for(user, page)
        grant_page!(session, page.id, level, user)

      _ ->
        :ok
    end

    # Its copy too, when its suggestion is still open.
    with %{} = branch <- open_branch(session),
         do: grant_page!(session, branch.branch_page_id, "edit", user)

    session
  end

  def list_activities(%Session{} = session) do
    Repo.all(
      from activity in Activity,
        where: activity.session_id == ^session.id,
        order_by: [asc: activity.position]
    )
  end

  @doc "A session with its activities, those streaming as they are so far."
  def session_detail(%Session{} = session) do
    activities = list_activities(session)
    streamed = Map.new(streamed(session.id, activities), &{&1.id, &1})

    %{
      session: serialize_session(session),
      activities: Enum.map(activities, &Map.get(streamed, &1.id, serialize_activity(&1)))
    }
  end

  @doc "The latest streamed versions of the session's running activities."
  def streamed_activities(%Session{} = session),
    do: streamed(session.id, list_activities(session))

  # A streamed version holds while the activity it was streamed on is the one written last
  # (same `updatedAt`); one streamed as the activity was written again is dropped.
  defp streamed(session_id, activities) do
    written = Map.new(activities, &{&1.id, &1})

    Enum.filter(Streams.for_session(session_id), fn streamed ->
      current? =
        case written[streamed.id] do
          %Activity{status: status, updated_at: at} ->
            status in ["running", "waiting"] and at == streamed.updatedAt

          nil ->
            false
        end

      unless current?, do: Streams.delete(streamed.id)
      current?
    end)
  end

  # The agent's side (`BackendWeb.AgentApiController`, `BackendWeb.AgentChannel`)

  @doc "A session of the agent's own."
  def agent_session(agent, session_id) do
    case get_session(session_id) do
      %Session{agent_id: id} = session when id == agent.id -> {:ok, session}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Whom the session's current turn is for: the author of the message the agent took last (set as it
  takes it, so a turn keeps its person), or before it took one, who started the session; `nil` for
  a session the agent started and no one wrote in. In a session the agent may only do what this
  person may do too, and only they answer its approvals.
  """
  def turn_prompter(%Session{} = session) do
    author_id =
      cond do
        session.turn > 0 -> session.turn_by
        session.started_by != session.agent_id -> session.started_by
        true -> nil
      end

    case author_id && Repo.get(WorkspaceUser, author_id) do
      %WorkspaceUser{} = user -> user
      _ -> nil
    end
  end

  @doc "The agent's sessions it is working on, or should be: also those with a message waiting."
  def active_agent_sessions(agent) do
    waiting_message =
      from a in Activity,
        where: a.kind == "user_message" and a.status == "pending",
        select: a.session_id

    Repo.all(
      from s in Session,
        where:
          s.agent_id == ^agent.id and is_nil(s.finished_at) and
            (s.state in ["pending", "running", "waiting"] or s.id in subquery(waiting_message)),
        order_by: [desc: s.updated_at]
    )
  end

  @doc "The agent starts a session itself: `title`, and optionally the `pageId` it is about."
  def start_agent_session(agent, attrs) do
    title = attrs |> value(:title) |> to_string() |> String.trim()

    with {:ok, agent} <- get_agent(agent.workspace_id, agent.id),
         {:ok, page} <- visible_page(agent.user, value(attrs, :pageId)),
         false <- title == "" do
      Delivery.transaction(fn ->
        session =
          Repo.insert!(%Session{
            workspace_id: agent.workspace_id,
            agent_id: agent.id,
            started_by: agent.id,
            page_id: page && page.id,
            title: title_from(title),
            state: "running"
          })

        append_session_event!(session, agent.id)
        session
      end)
    else
      true -> {:error, :invalid_title}
      error -> error
    end
  end

  @doc """
  The agent changes its session: `title`, `agentData`, and `state` `running`, `idle` or `failed`.
  Ending a turn (`idle`, `failed`) records `stopReason` on the turn's message.
  """
  def update_agent_session(agent, session_id, attrs) do
    with {:ok, session} <- agent_session(agent, session_id) do
      Delivery.transaction(fn ->
        session = lock_session!(session.id)
        state = value(attrs, :state)
        title = value(attrs, :title)
        agent_data = value(attrs, :agentData)

        changes =
          %{}
          |> put_if(
            is_binary(title) and String.trim(title) != "",
            :title,
            title && title_from(title)
          )
          |> put_if(is_map(agent_data), :agent_data, agent_data)
          |> put_if(state in ["running", "idle", "failed"], :state, state)

        cond do
          state != nil and state not in ["running", "idle", "failed"] ->
            Repo.rollback(:invalid_state)

          session.finished_at && state == "running" ->
            Repo.rollback(:finished)

          changes == %{} ->
            session

          true ->
            old_state = session.state
            if state in ["idle", "failed"], do: end_turn!(session, value(attrs, :stopReason))
            updated = update_session!(session, changes, agent.id)

            if state in ["idle", "failed"] and old_state != state do
              Events.after_commit(fn ->
                Backend.Notifications.Triggers.on_agent_session_state_changed(
                  updated,
                  old_state,
                  state
                )
              end)
            end

            updated
        end
      end)
    end
  end

  # The turn's activities the agent left running end with it (a program that stopped can't).
  defp end_turn!(session, stop_reason) do
    open =
      Repo.all(
        from a in Activity,
          where:
            a.session_id == ^session.id and a.turn == ^session.turn and
              a.kind != "user_message" and a.status in ["running", "waiting"] and
              fragment("(?->'access') IS NULL", a.data)
      )

    for activity <- open, do: put_activity!(session, %{activity | status: "cancelled"})

    case Repo.get_by(Activity, session_id: session.id, kind: "user_message", turn: session.turn) do
      %Activity{} = message when session.turn > 0 ->
        put_activity!(session, %{
          message
          | data:
              Map.merge(message.data, %{
                "stopReason" => if(is_binary(stop_reason), do: stop_reason, else: "end_turn"),
                "endedAt" => DateTime.to_iso8601(DateTime.utc_now())
              })
        })

      _ ->
        :ok
    end
  end

  @agent_kinds ~w(assistant_message thought tool_call plan approval error)

  @html_max_bytes 512 * 1024
  @html_max_height 2000

  @doc """
  Shows a page the agent wrote in its session (an `html` activity): stored as a file, framed by
  the client without network access. Pages sized by the viewport (`vh`) are refused, since the
  frame takes the page's height.
  """
  def show_html(%Session{} = session, title, html, height) do
    cond do
      not is_binary(title) or String.trim(title) == "" ->
        {:error, "The page needs a title."}

      not is_binary(html) or html == "" ->
        {:error, "The page needs HTML."}

      byte_size(html) > @html_max_bytes ->
        {:error, "The page is larger than 512 KB."}

      Regex.match?(~r/(?<![\w.+\/])(?:\d+(?:\.\d+)?|\.\d+)[sld]?vh(?![\w-])/i, html) ->
        {:error, "Don't size the page with vh units: its frame takes the page's height."}

      true ->
        agent = Repo.get!(WorkspaceUser, session.agent_id)

        with {:ok, asset} <- Backend.Files.create_html_asset(session.workspace_id, agent, html) do
          Delivery.transaction(fn ->
            session = lock_session!(session.id)

            put_activity!(session, %Activity{
              id: Ecto.UUID.generate(),
              session_id: session.id,
              position: next_position(session),
              turn: session.turn,
              kind: "html",
              status: "completed",
              data: %{
                "title" => title |> String.trim() |> String.slice(0, 200),
                "height" => html_height(height),
                "fileId" => asset.id
              }
            })
          end)
        end
    end
  end

  defp html_height(height) when is_number(height),
    do: height |> round() |> max(80) |> min(@html_max_height)

  defp html_height(_), do: 400

  @doc """
  Records a workspace change made by the agent during `session` as a first-class `"change"`
  activity in the timeline so people can inspect diffs and jump directly to edited pages,
  branches, or tables.
  """
  def record_change(%Session{} = session, data) when is_map(data) do
    Delivery.transaction(fn ->
      session = lock_session!(session.id)

      put_activity!(session, %Activity{
        id: Ecto.UUID.generate(),
        session_id: session.id,
        position: next_position(session),
        turn: session.turn,
        kind: "change",
        status: "completed",
        data: data
      })
    end)
  end

  def record_change(nil, _data), do: {:ok, nil}

  @doc "The HTML of a page shown in a session `user` can see."
  def session_html(user, session_id, activity_id) do
    with {:ok, session} <- fetch_visible_session(user, session_id),
         {:ok, activity_id} <- cast_id(activity_id),
         %Activity{kind: "html", data: %{"fileId" => file_id}} <-
           Repo.get_by(Activity, id: activity_id, session_id: session.id),
         %Backend.Files.FileAsset{} = asset <- Repo.get(Backend.Files.FileAsset, file_id),
         {:ok, html} <- Backend.Files.fetch(asset) do
      {:ok, html}
    else
      {:error, :not_found} = error -> error
      _ -> {:error, :not_found}
    end
  end

  @statuses ~w(running waiting completed failed cancelled)

  # What n writes in an activity's data, never the agent: whom an access request asks, and for which
  # page.
  @server_data ~w(access for shared)

  @doc """
  The agent writes an activity of its session: creates it with the id it chose, or changes it
  (`kind`, `status`, `data`). Of a person's message it only takes it: `status` `completed` makes it
  the next turn, last of the timeline; once taken, or cancelled, it can't be taken
  (`already_taken`, `invalid_activity`). Everyone who can see the session hears of it.
  """
  def put_agent_activity(agent, session_id, activity_id, attrs) do
    kind = value(attrs, :kind)
    status = value(attrs, :status)
    data = value(attrs, :data)

    with {:ok, session} <- agent_session(agent, session_id),
         {:ok, activity_id} <- cast_id(activity_id) do
      Delivery.transaction(fn ->
        session = lock_session!(session.id)

        case Repo.get(Activity, activity_id) do
          %Activity{session_id: id} when id != session.id ->
            Repo.rollback(:not_found)

          _ when session.finished_at != nil ->
            Repo.rollback(:finished)

          %Activity{kind: "user_message", status: "pending"} = message ->
            if status == "completed",
              do: take_message!(session, message),
              else: Repo.rollback(:invalid_activity)

          %Activity{kind: "user_message", status: "completed"} ->
            Repo.rollback(:already_taken)

          %Activity{kind: "user_message"} ->
            Repo.rollback(:invalid_activity)

          existing ->
            cond do
              kind not in @agent_kinds or status not in @statuses or not is_map(data) ->
                Repo.rollback(:invalid_activity)

              existing && existing.kind != kind ->
                Repo.rollback(:invalid_activity)

              true ->
                activity =
                  existing ||
                    %Activity{
                      id: activity_id,
                      session_id: session.id,
                      position: next_position(session),
                      turn: session.turn,
                      kind: kind
                    }

                data =
                  data
                  |> Map.drop(@server_data)
                  |> Map.merge(Map.take(activity.data || %{}, @server_data))

                activity = put_activity!(session, %{activity | status: status, data: data})
                settle_state!(session, activity)
                activity
            end
        end
      end)
    end
  end

  defp take_message!(session, message) do
    turn = session.turn + 1

    message =
      put_activity!(session, %{
        message
        | status: "completed",
          turn: turn,
          position: next_position(session),
          data: Map.put(message.data, "startedAt", DateTime.to_iso8601(DateTime.utc_now()))
      })

    update_session!(
      session,
      %{turn: turn, turn_by: get_in(message.data, ["author", "id"]), state: "running"},
      session.agent_id
    )

    message
  end

  # Waiting while an approval waits, running while the agent works.
  defp settle_state!(session, activity \\ nil) do
    waiting? =
      Repo.exists?(
        from a in Activity,
          where: a.session_id == ^session.id and a.kind == "approval" and a.status == "waiting"
      )

    state =
      cond do
        waiting? -> "waiting"
        session.state == "waiting" -> "running"
        session.state == "pending" -> "running"
        activity && activity.status in ["running", "waiting"] -> "running"
        true -> session.state
      end

    last_message? = activity && activity.kind == "assistant_message"

    if state != session.state or last_message?,
      do: update_session!(session, %{state: state}, session.agent_id),
      else: session
  end

  @doc """
  The agent's activity as it is while it runs (`data`): to those who have the session open, not
  logged. The activity must have been written first, running or waiting. The streamed version
  keeps the `updatedAt` of the one written: once it is written again, what was streamed before
  is older.
  """
  def stream_agent_activity(agent, session_id, activity_id, attrs) do
    data = value(attrs, :data)

    with {:ok, session} <- agent_session(agent, session_id),
         {:ok, activity_id} <- cast_id(activity_id),
         %Activity{session_id: id} = activity when id == session.id <-
           Repo.get(Activity, activity_id),
         true <- is_map(data) and activity.status in ["running", "waiting"] do
      streamed = serialize_activity(%{activity | data: data})

      Streams.put(session.id, streamed)
      Endpoint.broadcast("agent_session:#{session.id}", "activity", streamed)
      :ok
    else
      false -> {:error, :invalid_activity}
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  @doc "A session as the agent sees it, in its events and the agent API."
  def serialize_agent_session(%Session{} = session) do
    page = session.page_id && Repo.get(Block, session.page_id)
    starter = Repo.get(WorkspaceUser, session.started_by)

    %{
      id: session.id,
      title: session.title,
      state: session.state,
      turn: session.turn,
      page: page && %{id: page.id, title: page.text},
      blockIds: session.block_ids,
      mode: session.mode,
      startedBy: starter && %{id: starter.id, name: starter.name},
      turnBy:
        case turn_prompter(session) do
          %WorkspaceUser{} = person -> %{id: person.id, name: person.name}
          nil -> nil
        end,
      agentData: session.agent_data
    }
  end

  # Writing

  defp lock_session!(id),
    do: Repo.one!(from s in Session, where: s.id == ^id, lock: "FOR UPDATE")

  defp next_position(session) do
    Repo.one(
      from a in Activity,
        where: a.session_id == ^session.id,
        select: coalesce(max(a.position), 0)
    ) + 1
  end

  # Saves an activity; those who can see the session hear of it (`agent_activity.updated`).
  defp put_activity!(session, %Activity{} = activity) do
    now = DateTime.utc_now()

    activity =
      Repo.insert!(%{activity | inserted_at: activity.inserted_at || now, updated_at: now},
        on_conflict: {:replace, [:status, :data, :turn, :position, :updated_at]},
        conflict_target: :id,
        returning: true
      )

    Streams.delete(activity.id)

    Events.append!(session.workspace_id, "agent_activity.updated",
      actor_id: session.agent_id,
      subject_type: "agent_activity",
      subject_id: activity.id,
      data: %{"sessionId" => session.id}
    )

    if activity.status == "waiting" do
      Events.after_commit(fn ->
        Backend.Notifications.Triggers.on_agent_activity_waiting(session, activity)
      end)
    end

    activity
  end

  defp update_session!(session, changes, actor_id) do
    session = session |> Ecto.Changeset.change(changes) |> Repo.update!(force: true)
    append_session_event!(session, actor_id)
    session
  end

  defp append_agent_event!(session, type, data) do
    Delivery.append!(
      session.agent_id,
      type,
      session.id,
      Map.put(data, "session", serialize_agent_session(session))
    )
  end

  defp put_if(map, true, key, value), do: Map.put(map, key, value)
  defp put_if(map, _condition, _key, _value), do: map

  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end

  # Serialization

  def serialize_session(%Session{} = session) do
    agent = Repo.get(WorkspaceUser, session.agent_id)
    starter = Repo.get(WorkspaceUser, session.started_by)
    page = session.page_id && Repo.get(Block, session.page_id)

    last_message =
      Repo.one(
        from activity in Activity,
          where: activity.session_id == ^session.id and activity.kind == "assistant_message",
          order_by: [desc: activity.position],
          limit: 1,
          select: activity.data
      )

    held =
      Repo.aggregate(
        from(a in Activity,
          where: a.session_id == ^session.id and a.kind == "user_message" and a.status == "held"
        ),
        :count
      )

    approval =
      if session.state == "waiting" do
        Repo.one(
          from activity in Activity,
            where:
              activity.session_id == ^session.id and activity.kind == "approval" and
                activity.status == "waiting",
            order_by: [desc: activity.position],
            limit: 1
        )
      end

    %{
      id: session.id,
      agentId: session.agent_id,
      agentName: agent && agent.name,
      startedBy: starter && %{id: starter.id, name: starter.name},
      turnBy:
        case turn_prompter(session) do
          %WorkspaceUser{} = person -> %{id: person.id, name: person.name}
          nil -> nil
        end,
      pageId: session.page_id,
      pageTitle: page && page.text,
      blockIds: session.block_ids,
      mode: session.mode,
      branch: serialize_session_branch(session, page),
      suggested: session.suggested,
      finishedAt: session.finished_at,
      finishedBy:
        case session.finished_by && Repo.get(WorkspaceUser, session.finished_by) do
          %WorkspaceUser{} = user -> %{id: user.id, name: user.name}
          _ -> nil
        end,
      visibility: session.visibility,
      title: session.title,
      state: session.state,
      lastMessage: last_message && String.slice(last_message["text"] || "", 0, 400),
      approval: approval && serialize_activity(approval),
      heldMessages: held,
      insertedAt: session.inserted_at,
      updatedAt: session.updated_at
    }
  end

  # As `BackendWeb.BranchController` serializes branches, for the merge view.
  defp serialize_session_branch(%Session{branch_id: nil}, _page), do: nil

  defp serialize_session_branch(session, page) do
    case Repo.get(Backend.Branches.Branch, session.branch_id) do
      nil ->
        nil

      branch ->
        creator = Repo.get(WorkspaceUser, branch.created_by)

        %{
          id: branch.id,
          name: branch.name,
          kind: branch.kind,
          status: branch.status,
          pageId: branch.page_id,
          branchPageId: branch.branch_page_id,
          createdBy: creator && %{id: creator.id, name: creator.name},
          pageTitle: page && page.text,
          insertedAt: branch.inserted_at
        }
    end
  end

  def serialize_activity(%Activity{} = activity) do
    %{
      id: activity.id,
      position: activity.position,
      turn: activity.turn,
      kind: activity.kind,
      status: activity.status,
      data: activity.data,
      insertedAt: activity.inserted_at,
      updatedAt: activity.updated_at
    }
  end

  # Prompts

  @doc "A block's text with mentions written as their labels."
  def block_prompt(%Block{text_spans: spans}) do
    spans
    |> Enum.map(fn span ->
      case span do
        %{"attributes" => %{"mention" => %{"label" => label}}} -> label
        %{"insert" => insert} -> insert
        _ -> ""
      end
    end)
    |> Enum.join()
    |> String.trim()
  end

  @doc """
  The session's messages the agent hasn't taken yet, in order, each with what to send the agent
  (`text`): for a restarted program to know them again.
  """
  def agent_queue(%Session{} = session) do
    Repo.all(
      from a in Activity,
        where: a.session_id == ^session.id and a.kind == "user_message" and a.status == "pending",
        order_by: a.position
    )
    |> Enum.map(&%{message: serialize_activity(&1), text: prompt_text(session, &1)})
  end

  # What to send the agent for a message. The first it takes also says who it is and where.
  defp prompt_text(session, message) do
    text = message.data["text"]
    name = get_in(message.data, ["author", "name"]) || "Someone"

    first? =
      session.turn == 0 and
        not Repo.exists?(
          from a in Activity,
            where:
              a.session_id == ^session.id and a.kind == "user_message" and
                a.status == "pending" and a.position < ^message.position
        )

    cond do
      access = message.data["access"] ->
        if access["allowed"],
          do:
            "(#{name} let you read the page with id #{access["pageId"]} in this session. Go on with what you were doing.)",
          else:
            "(#{name} didn't let you read the page with id #{access["pageId"]}. Go on without it.)"

      first? ->
        first_prompt(session, name, text)

      page_id = message.data["branchPageId"] ->
        """
        #{text}

        (Your earlier suggestions were reviewed. Suggest these changes on a new copy of the page, \
        page id #{page_id}, read from it again first.)\
        """

      true ->
        text
    end
  end

  defp first_prompt(session, name, prompt) do
    agent_user = Repo.get!(WorkspaceUser, session.agent_id)
    agent_row = Repo.get(Agent, session.agent_id)
    page = session.page_id && Repo.get(Block, session.page_id)

    where =
      if page do
        page_prompt(session, page, name)
      else
        """
        #{name} started this conversation with you in Draftet. The `draftet` MCP tools read, search, and \
        edit pages, tables, and apps; anything you write shows as written by you. Answer in \
        Markdown, and link pages or tables you reference as `[Title](/p/<id>)`.\
        """
      end

    instructions_section =
      case agent_row && String.trim(agent_row.instructions || "") do
        text when is_binary(text) and text != "" ->
          "\n\nAgent instructions:\n#{text}"

        _ ->
          ""
      end

    """
    You are #{agent_user.name}, an agent in Draftet, a workspace for pages, tables, and apps. #{where} You reach \
    the pages and tables available to you and this conversation's page; for another page #{name} can see, \
    such as one linked here, ask with `request_page`.#{instructions_section}

    #{name}: #{prompt}
    """
  end

  defp page_prompt(session, page, name) do
    branch =
      session.mode == "suggest" && session.branch_id &&
        Repo.get(Backend.Branches.Branch, session.branch_id)

    # In a suggesting session the agent works on the copy, so it gets the copy's block ids.
    copy_id = fn id -> if branch, do: branch.block_ids[id] || id, else: id end

    blocks =
      Repo.all(from b in Block, where: b.id in ^session.block_ids and b.alive)
      |> Map.new(&{&1.id, &1})

    selected =
      for id <- session.block_ids, block = blocks[id] do
        "- [#{copy_id.(id)}] (#{block.type}) #{String.slice(block_prompt(block), 0, 300)}"
      end

    pointed =
      if selected == [],
        do: "",
        else: "\n\n#{name} pointed at these blocks:\n" <> Enum.join(selected, "\n")

    how =
      if branch do
        """
        Don't change the page itself: make your changes on its copy, page id \
        #{branch.branch_page_id}, which #{name} reviews and merges into the page. Use the `draftet` MCP \
        tools to read the page and change the copy. Then answer briefly in Markdown with what you \
        changed.\
        """
      else
        """
        Use the `draftet` MCP tools to read the page and, when the request asks for it, to change it: \
        anything you write there shows as written by you. Then answer briefly in Markdown.\
        """
      end

    """
    #{name} asks you about the page "#{page.text}" (page id #{page.id}). #{how}#{pointed}\
    """
  end

  defp title_from(prompt) do
    prompt = prompt |> String.replace(~r/\s+/, " ") |> String.trim()
    if String.length(prompt) > 80, do: String.slice(prompt, 0, 79) <> "…", else: prompt
  end

  # Helpers

  defp visible_page(_user, nil), do: {:ok, nil}

  defp visible_page(user, page_id) do
    with {:ok, id} <- Ecto.UUID.cast(page_id),
         %Block{} = page <- Repo.get_by(Block, id: id, workspace_id: user.workspace_id),
         true <- Authz.can?(user, :view, page) do
      {:ok, page}
    else
      _ -> {:error, :not_found}
    end
  end

  # The blocks the person pointed at must be on the page; at most 50.
  defp page_blocks(_page, nil), do: {:ok, []}
  defp page_blocks(nil, _ids), do: {:error, :not_found}

  defp page_blocks(page, ids) when is_list(ids) and length(ids) <= 50 do
    ids = ids |> Enum.map(&Ecto.UUID.cast/1) |> Enum.uniq()

    with true <- Enum.all?(ids, &match?({:ok, _}, &1)),
         ids = Enum.map(ids, &elem(&1, 1)),
         true <-
           ids == [] or
             Blocks.containing_page_ids(page.workspace_id, ids) == [page.id] do
      {:ok, ids}
    else
      _ -> {:error, :not_found}
    end
  end

  defp page_blocks(_page, _ids), do: {:error, :not_found}

  defp append_session_event!(session, actor_id, data \\ %{}) do
    Events.append!(session.workspace_id, "agent_session.updated",
      actor_id: actor_id,
      subject_type: "agent_session",
      subject_id: session.id,
      data: Map.put(data, "sessionId", session.id)
    )
  end

  defp value(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, to_string(key))
end
