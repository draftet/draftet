defmodule Backend.Authz.Classes do
  @moduledoc """
  Many users' capabilities on blocks and conversations, without checking them one by one.

  On a block, a user's capabilities are what their account type gives (workspace owners
  everything, members what every member is given), joined with the roles of the bindings that
  reach the block (`Backend.Authz.block_bindings/2`) and are theirs: on them, or on a group of
  theirs. Grants only add up. So a block is answered with one mask per account type, the
  default, and the users it is shared with: each gets their default joined with their shares'
  roles. That costs one step per binding and group member reaching the block, however many
  users there are and however many other pages are shared with them, and needs no one's
  bindings but the block's. A conversation is decided by its page, or as a block by its own
  bindings and its Space's when it has none.

  For resources strictly inside an `app` (such as the app's owned database and its tables),
  capabilities inherited from the app and above apply only to users with `:edit_content` on the
  app; others receive only explicit resource bindings below the app.

  `describe/3` reads a block's bindings once; `slice/2` keeps of them only those for some users,
  so the users can be answered apart, in parallel (`Backend.WorkspaceDelivery.PageWorker`).
  """

  import Bitwise

  alias Backend.Authz
  alias Backend.Blocks.Block
  alias Backend.Messages.Conversation
  alias Backend.Permissions.Capabilities

  @doc """
  What users are being answered for: `principals` (`Backend.Authz.user_principals/2`) of the
  users, and from them the active users of each account type and of each group.
  """
  def context(principals) do
    %{principals: principals, by_type: type_users(principals), by_group: group_users(principals)}
  end

  @doc "The users of each account type, among the active ones."
  def type_users(principals) do
    for {user_id, %{member: %{account_type: type}}} <- principals,
        reduce: %{},
        do: (acc -> Map.update(acc, type, MapSet.new([user_id]), &MapSet.put(&1, user_id)))
  end

  @doc "The active users of each group."
  def group_users(principals) do
    for {user_id, %{member: %{}, groups: groups}} <- principals,
        group_id <- groups,
        reduce: %{},
        do: (acc -> Map.update(acc, group_id, MapSet.new([user_id]), &MapSet.put(&1, user_id)))
  end

  @doc """
  What answering `scope` needs besides the users, with its resources cached. `nil` for a
  deleted page's chat: no one sees it.
  """
  def describe(%Conversation{} = conversation, resources, index) do
    {described, _cache} =
      Authz.with_user_cache(resources, fn ->
        case Authz.conversation_scope(conversation) do
          :deleted ->
            nil

          {:block, block} ->
            describe_block(block, index)

          {:conversation, target} ->
            describe_bindings(
              target,
              true,
              Authz.space_owner(target.space_id),
              Authz.conversation_bindings(target, index)
            )
        end
      end)

    described
  end

  def describe(%Block{} = block, resources, index) do
    {described, _cache} = Authz.with_user_cache(resources, fn -> describe_block(block, index) end)
    described
  end

  defp describe_block(block, index) do
    {keepable, _key} = Authz.access_key(block)
    owner = Authz.personal_owner(block)
    bindings = Authz.block_bindings(block, index)
    described = describe_bindings(block, keepable, owner, bindings)

    case Authz.app_ancestor(block) do
      {app, below_app_ids} ->
        local_bindings =
          Enum.filter(
            bindings,
            &(&1.scope_type == "resource" and MapSet.member?(below_app_ids, &1.scope_id))
          )

        %{
          described
          | app_owned: %{
              app: describe_block(app, index),
              local: describe_bindings(block, keepable, nil, local_bindings)
            }
        }

      nil ->
        described
    end
  end

  defp describe_bindings(scope, keepable, owner, bindings) do
    {everyone, users, groups} =
      Enum.reduce(bindings, {0, %{}, %{}}, fn binding, {everyone, users, groups} ->
        mask = binding.role.capability_mask

        case binding.principal_type do
          "workspace_members" -> {everyone ||| mask, users, groups}
          "user" -> {everyone, add_mask(users, binding.principal_id, mask), groups}
          "group" -> {everyone, users, add_mask(groups, binding.principal_id, mask)}
          _app -> {everyone, users, groups}
        end
      end)

    %{
      block: scope,
      keepable: keepable,
      owner: owner,
      personal: owner != nil,
      everyone: everyone,
      users: users,
      groups: groups,
      app_owned: nil
    }
  end

  @doc "`described` with only the user grants for users `keep?` accepts."
  def slice(described, keep?) when is_function(keep?, 1) do
    sliced = %{described | users: Map.filter(described.users, fn {id, _mask} -> keep?.(id) end)}

    case sliced.app_owned do
      %{app: app, local: local} ->
        %{sliced | app_owned: %{app: slice(app, keep?), local: slice(local, keep?)}}

      nil ->
        sliced
    end
  end

  @doc "What users of `account_type` the block isn't shared with have on a `described` block."
  def default_mask(%{app_owned: %{app: app, local: local}} = described, account_type) do
    if Capabilities.includes?(default_mask(app, account_type), :edit_content),
      do: plain_default(described, account_type),
      else: local_default(local, account_type)
  end

  def default_mask(described, account_type), do: plain_default(described, account_type)

  defp plain_default(described, account_type) do
    owner =
      if account_type == "owner" and not described.personal,
        do: Capabilities.mask(Capabilities.all()),
        else: 0

    if account_type in ["owner", "member"], do: owner ||| described.everyone, else: owner
  end

  # Local bindings below an app do not inherit workspace owner mask.
  defp local_default(local, account_type) do
    if account_type in ["owner", "member"], do: local.everyone, else: 0
  end

  @doc """
  `%{block_id => answers}` for `described` blocks (`describe/3`), for every user of `context`
  (`context/1`). `answers` is `%{default: %{account_type => mask}, own: %{user_id => mask}}`: a
  user's mask is their own if it differs from their account type's, else that (`mask/3`).
  Users missing from `context` are left out.
  """
  def evaluate(described, context, resources) do
    Map.new(described, fn entry ->
      default = Map.new(context.by_type, fn {type, _ids} -> {type, default_mask(entry, type)} end)
      {entry.block.id, %{default: default, own: own(entry, context, default, resources)}}
    end)
  end

  @doc "A user's mask on a block from its `evaluate/3` answers; 0 when it has none."
  def mask(answers, account_type, user_id) do
    case Map.fetch(answers.own, user_id) do
      {:ok, mask} -> mask
      :error -> Map.get(answers.default, account_type, 0)
    end
  end

  @doc """
  The blocks each user sees, from `evaluate/3`'s `answers` for `blocks`, in their order:
  `%{defaults: %{account_type => [{block, mask}]}, users: %{user_id => [{block, mask}]}}`. A user
  sees their account type's, and in `users` the blocks where they see more.
  """
  def visible(answers, blocks, account_types) do
    defaults =
      Map.new(account_types, fn type ->
        {type,
         for(
           block <- blocks,
           mask = Map.get(answers[block.id].default, type, 0),
           Capabilities.includes?(mask, :view),
           do: {block, mask}
         )}
      end)

    users =
      for block <- Enum.reverse(blocks),
          {user_id, mask} <- answers[block.id].own,
          Capabilities.includes?(mask, :view),
          reduce: %{} do
        users -> Map.update(users, user_id, [{block, mask}], &[{block, mask} | &1])
      end

    %{defaults: defaults, users: users}
  end

  defp own(%{app_owned: %{app: app, local: local}} = entry, context, default, _resources) do
    app_default =
      Map.new(context.by_type, fn {type, _ids} -> {type, default_mask(app, type)} end)

    app_own = own(app, context, app_default, %{})

    plain_default_map =
      Map.new(context.by_type, fn {type, _ids} -> {type, plain_default(entry, type)} end)

    plain_own = shared_masks(%{entry | app_owned: nil}, context, plain_default_map)

    local_default_map =
      Map.new(context.by_type, fn {type, _ids} -> {type, local_default(local, type)} end)

    local_own = shared_masks(local, context, local_default_map)

    candidates =
      (Map.keys(app_own) ++ Map.keys(plain_own) ++ Map.keys(local_own))
      |> Enum.uniq()

    for user_id <- candidates,
        type = type(context, user_id),
        type != nil,
        app_mask = Map.get(app_own, user_id, app_default[type]),
        mask =
          if(Capabilities.includes?(app_mask, :edit_content),
            do: Map.get(plain_own, user_id, plain_default_map[type]),
            else: Map.get(local_own, user_id, local_default_map[type])
          ),
        mask != default[type],
        into: %{},
        do: {user_id, mask}
  end

  defp own(entry, context, default, _resources) do
    entry
    |> shared_masks(context, default)
    |> Map.reject(fn {user_id, mask} -> mask == default[type(context, user_id)] end)
  end

  # The masks of the users a block is shared with, and of its personal Space's owner.
  defp shared_masks(entry, context, default) do
    shared =
      Enum.reduce(entry.groups, %{}, fn {group_id, mask}, acc ->
        Enum.reduce(Map.get(context.by_group, group_id, []), acc, &add_mask(&2, &1, mask))
      end)

    shared = Map.merge(entry.users, shared, fn _id, a, b -> a ||| b end)

    shared =
      case entry.owner && type(context, entry.owner) do
        nil -> shared
        type -> add_mask(shared, entry.owner, owner_mask(type))
      end

    for {user_id, extra} <- shared,
        type = type(context, user_id),
        type != nil,
        mask = Map.fetch!(default, type) ||| extra,
        into: %{},
        do: {user_id, mask}
  end

  # What owning a personal Space adds there.
  defp owner_mask(account_type) do
    if account_type == "owner",
      do: Capabilities.mask(Capabilities.all()) ||| Capabilities.personal_owner_mask(),
      else: Capabilities.personal_owner_mask()
  end

  defp type(context, user_id) do
    case Map.get(context.principals, user_id) do
      %{member: %{account_type: type}} -> type
      _ -> nil
    end
  end

  defp add_mask(masks, id, mask), do: Map.update(masks, id, mask, &(&1 ||| mask))
end
