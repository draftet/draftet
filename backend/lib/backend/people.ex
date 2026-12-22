defmodule Backend.People do
  @moduledoc false

  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Authz
  alias Backend.Blocks.Block
  alias Backend.Messages.{Conversation, Message}
  alias Backend.Permissions.RoleBinding
  alias Backend.Repo
  alias Backend.Workspaces.Workspace

  @default_limit 20
  @max_limit 50

  def search(requester, resource, query \\ "", opts \\ []) do
    limit = opts |> Keyword.get(:limit, @default_limit) |> min(@max_limit) |> max(1)
    query = query |> to_string() |> String.trim()
    workspace_id = resource.workspace_id

    if can_view_resource?(requester, resource) do
      candidate_ids =
        if full_directory?(requester, workspace_id) do
          nil
        else
          contextual_user_ids(resource, requester.id)
        end

      WorkspaceUser
      |> where([user], user.workspace_id == ^workspace_id and user.status == "active")
      |> maybe_limit_to_ids(candidate_ids)
      |> maybe_search(query)
      |> order_by([user], asc: fragment("lower(?)", user.name), asc: user.id)
      |> limit(^(limit * 3))
      |> Repo.all()
      |> then(fn users ->
        Authz.with_cache(fn ->
          users
          |> Enum.filter(&can_view_resource?(&1, resource))
          |> usable_agents_only(requester)
          |> usable_apps_only(requester)
          |> Enum.take(limit)
        end)
      end)
    else
      []
    end
  end

  @doc """
  Workspace principals that `requester` may share `resource` with: includes active members,
  guests, agents, and apps the requester can use, even when they do not yet have access to
  `resource`.
  """
  def search_share_targets(requester, resource, query \\ "", opts \\ []) do
    limit = opts |> Keyword.get(:limit, @default_limit) |> min(@max_limit) |> max(1)
    query = query |> to_string() |> String.trim()
    workspace_id = resource.workspace_id

    if can_view_resource?(requester, resource) do
      candidate_ids =
        if full_directory?(requester, workspace_id) do
          nil
        else
          contextual_user_ids(resource, requester.id) ++
            Enum.map(Backend.Agents.list_agents(requester), & &1.id) ++
            Enum.map(Backend.Apps.list_apps(requester), & &1.id)
        end

      WorkspaceUser
      |> where([user], user.workspace_id == ^workspace_id and user.status == "active")
      |> maybe_limit_to_ids(candidate_ids)
      |> maybe_search(query)
      |> order_by([user], asc: fragment("lower(?)", user.name), asc: user.id)
      |> limit(^(limit * 3))
      |> Repo.all()
      |> then(fn users ->
        Authz.with_cache(fn ->
          users
          |> usable_agents_only(requester)
          |> usable_apps_only(requester)
          |> Enum.take(limit)
        end)
      end)
    else
      []
    end
  end

  def visible_by_ids(requester, resource, ids) do
    ids = Enum.uniq(ids)

    if can_view_resource?(requester, resource) do
      allowed_ids =
        if full_directory?(requester, resource.workspace_id) do
          ids
        else
          contextual_ids = MapSet.new(contextual_user_ids(resource, requester.id))
          Enum.filter(ids, &MapSet.member?(contextual_ids, &1))
        end

      Repo.all(
        from user in WorkspaceUser,
          where:
            user.workspace_id == ^resource.workspace_id and user.status == "active" and
              user.id in ^allowed_ids
      )
      |> then(fn users ->
        Authz.with_cache(fn -> Enum.filter(users, &can_view_resource?(&1, resource)) end)
      end)
    else
      []
    end
  end

  # An agent is offered to those who can use it: who can view its page.
  defp usable_agents_only(users, requester) do
    if Enum.any?(users, &(&1.account_type == "agent")) do
      usable = MapSet.new(Backend.Agents.list_agents(requester), & &1.id)
      Enum.filter(users, &(&1.account_type != "agent" or MapSet.member?(usable, &1.id)))
    else
      users
    end
  end

  # An app likewise: who can use it may share with it (`Backend.Apps`).
  defp usable_apps_only(users, requester) do
    if Enum.any?(users, &(&1.account_type == "app")) do
      usable = MapSet.new(Backend.Apps.list_apps(requester), & &1.id)
      Enum.filter(users, &(&1.account_type != "app" or MapSet.member?(usable, &1.id)))
    else
      users
    end
  end

  def serialize(%WorkspaceUser{} = user),
    do: %{
      id: user.id,
      name: user.name,
      avatar: user.avatar,
      agent: user.account_type == "agent",
      app: user.account_type == "app"
    }

  defp full_directory?(requester, workspace_id) do
    workspace = Repo.get!(Workspace, workspace_id)
    Authz.can?(requester, :browse_member_directory, workspace)
  end

  defp contextual_user_ids(%Conversation{} = conversation, requester_id) do
    conversation = authorization_conversation(conversation)

    conversation_ids =
      [conversation.id] ++
        Repo.all(
          from thread in Conversation,
            where: thread.parent_conversation_id == ^conversation.id,
            select: thread.id
        )

    message_authors =
      Repo.all(
        from message in Message,
          where: message.conversation_id in ^conversation_ids,
          distinct: true,
          select: message.author_id
      )

    (direct_subjects(conversation.workspace_id, conversation.id) ++
       message_authors ++ [conversation.created_by, requester_id])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp contextual_user_ids(%Block{} = block, requester_id) do
    resource = Authz.authorization_resource(block)

    (direct_subjects(resource.workspace_id, resource.id) ++
       [resource.created_by, resource.updated_by, requester_id])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp direct_subjects(workspace_id, resource_id) do
    Repo.all(
      from binding in RoleBinding,
        where:
          binding.workspace_id == ^workspace_id and binding.scope_type == "resource" and
            binding.scope_id == ^resource_id and binding.principal_type == "user",
        select: binding.principal_id
    )
  end

  defp authorization_conversation(%Conversation{
         kind: "message_thread",
         parent_conversation_id: id
       })
       when not is_nil(id),
       do: Repo.get!(Conversation, id)

  defp authorization_conversation(conversation), do: conversation

  defp can_view_resource?(user, %Conversation{} = conversation),
    do: Authz.can_conversation?(user, :view, conversation)

  defp can_view_resource?(user, %Block{} = block), do: Authz.can?(user, :view, block)

  defp maybe_limit_to_ids(query, nil), do: query
  defp maybe_limit_to_ids(query, ids), do: where(query, [user], user.id in ^ids)

  defp maybe_search(query, ""), do: query

  defp maybe_search(query, value) do
    pattern = "%#{escape_like(String.downcase(value))}%"
    where(query, [user], ilike(user.name, ^pattern))
  end

  defp escape_like(value), do: String.replace(value, ["%", "_", "\\"], &"\\#{&1}")
end
