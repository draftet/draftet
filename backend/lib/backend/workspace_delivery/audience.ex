defmodule Backend.WorkspaceDelivery.Audience do
  @moduledoc """
  Who among the online users an event is for, kept by the dispatcher: sessions only receive
  the messages and page changes their user can see.

  The dispatcher holds who each online user is (account type, groups:
  `Backend.Authz.user_principals/2`), loaded when they come online, and the workspace's bindings
  (`Backend.Authz.binding_index/1`). Blocks and conversations are answered for all of them at
  once (`Backend.Authz.Classes`), from the bindings reaching them: nothing is kept per user.

  A grant change (`grants_changed/2`) reloads only the bindings it changed, and the users whose
  groups or account type it changed. Who was loaded
  since `take_loaded/1` is kept, for whoever answers pages for some of the users
  (`Backend.WorkspaceDelivery.PageWorker`).
  """

  alias Backend.Authz
  alias Backend.Authz.Classes
  alias Backend.Messages.Conversation
  alias Backend.Permissions.Capabilities
  alias Backend.WorkspaceDelivery.Projector

  defstruct workspace_id: nil,
            users: %{},
            # Who each online user is, and the users still to load.
            principals: %{},
            pending: MapSet.new(),
            by_type: %{},
            by_group: %{},
            # The workspace's bindings (`Backend.Authz.binding_index/1`), and whether they are
            # read.
            index: nil,
            bindings: false,
            loaded: %{}

  def new(workspace_id), do: %__MODULE__{workspace_id: workspace_id}

  @doc "A session of `user` came online; counted, so the user leaves with their last one."
  def add_user(%__MODULE__{} = audience, user) do
    case Map.fetch(audience.users, user.id) do
      {:ok, entry} ->
        put_in(audience.users[user.id], %{entry | user: user, sessions: entry.sessions + 1})

      :error ->
        %{
          audience
          | users: Map.put(audience.users, user.id, %{user: user, sessions: 1}),
            pending: MapSet.put(audience.pending, user.id)
        }
    end
  end

  def remove_user(%__MODULE__{} = audience, user_id) do
    case Map.fetch(audience.users, user_id) do
      {:ok, %{sessions: 1}} ->
        audience = forget(audience, user_id)
        %{audience | users: Map.delete(audience.users, user_id)}

      {:ok, entry} ->
        put_in(audience.users[user_id], %{entry | sessions: entry.sessions - 1})

      :error ->
        audience
    end
  end

  @doc """
  Grants changed (`Backend.PageSync.access_changes_since/2`): the `bindings` changed are read
  again, and the `users` whose groups or account type changed; `:all` for all of them.
  """
  def grants_changed(%__MODULE__{} = audience, %{users: user_ids, bindings: binding_ids}) do
    user_ids =
      if user_ids == :all,
        do: Map.keys(audience.users),
        else: Enum.filter(user_ids, &Map.has_key?(audience.users, &1))

    audience = Enum.reduce(user_ids, audience, &forget(&2, &1))

    bindings =
      cond do
        not audience.bindings or binding_ids == :all ->
          false

        binding_ids == [] ->
          true

        true ->
          Authz.reindex_bindings(audience.index, binding_ids, audience.workspace_id)
          true
      end

    %{
      audience
      | bindings: bindings,
        pending: MapSet.union(audience.pending, MapSet.new(user_ids))
    }
  end

  @doc "Grants may have changed for anyone."
  def invalidate(%__MODULE__{} = audience),
    do: grants_changed(audience, %{users: :all, bindings: :all})

  @doc """
  The bindings and the users not loaded yet, loaded: what changed since is read
  (`grants_changed/2`).
  """
  def load_all(%__MODULE__{} = audience), do: load(audience)

  @doc "Who was loaded since the last call, `%{user_id => principal}`, and the audience."
  def take_loaded(%__MODULE__{} = audience), do: {audience.loaded, %{audience | loaded: %{}}}

  @doc "The online user's account type, `nil` when not an active member."
  def account_type(%__MODULE__{} = audience, user_id) do
    case audience.principals[user_id] do
      %{member: %{account_type: type}} -> type
      _ -> nil
    end
  end

  # Drops what is known about the user.
  defp forget(audience, user_id) do
    {principal, principals} = Map.pop(audience.principals, user_id)

    {by_type, by_group} =
      case principal do
        %{member: %{account_type: type}, groups: groups} ->
          {remove_from(audience.by_type, type, user_id),
           Enum.reduce(groups, audience.by_group, &remove_from(&2, &1, user_id))}

        _ ->
          {audience.by_type, audience.by_group}
      end

    %{
      audience
      | principals: principals,
        pending: MapSet.delete(audience.pending, user_id),
        by_type: by_type,
        by_group: by_group
    }
  end

  defp remove_from(sets, key, user_id) do
    case Map.fetch(sets, key) do
      {:ok, set} ->
        set = MapSet.delete(set, user_id)
        if MapSet.size(set) == 0, do: Map.delete(sets, key), else: Map.put(sets, key, set)

      :error ->
        sets
    end
  end

  defp add_to(sets, key, user_id),
    do: Map.update(sets, key, MapSet.new([user_id]), &MapSet.put(&1, user_id))

  # The bindings, and the users not loaded yet, all at once.
  defp load(audience) do
    audience =
      cond do
        audience.bindings ->
          audience

        audience.index ->
          Authz.load_bindings(audience.index, audience.workspace_id)
          %{audience | bindings: true}

        true ->
          %{audience | index: Authz.binding_index(audience.workspace_id), bindings: true}
      end

    if MapSet.size(audience.pending) == 0 do
      audience
    else
      loaded = Authz.user_principals(MapSet.to_list(audience.pending), audience.workspace_id)

      Enum.reduce(loaded, %{audience | pending: MapSet.new()}, fn {user_id, principal},
                                                                  audience ->
        audience = %{
          audience
          | principals: Map.put(audience.principals, user_id, principal),
            loaded: Map.put(audience.loaded, user_id, principal)
        }

        case principal do
          %{member: %{account_type: type}, groups: groups} ->
            %{
              audience
              | by_type: add_to(audience.by_type, type, user_id),
                by_group: Enum.reduce(groups, audience.by_group, &add_to(&2, &1, user_id))
            }

          _ ->
            audience
        end
      end)
    end
  end

  @doc """
  `:all`, or `%{user_id => visible}` for the users `event` is for: `true`, or for page changes
  the ids of the blocks they can see. `prepared` is `Backend.WorkspaceDelivery.Projector.prepare/1`'s.
  """
  def recipients(%__MODULE__{} = audience, event, prepared) do
    case Projector.audience(event, prepared) do
      :all ->
        {:all, audience}

      {:users, user_ids} ->
        {Map.new(user_ids, &{&1, true}), audience}

      {:conversation, nil} ->
        {%{}, audience}

      {:conversation, conversation} ->
        {viewers, audience} = viewers(audience, conversation, prepared.authz)
        {Map.new(viewers, &{&1, true}), audience}

      {:blocks, blocks, page_ids, user_ids} ->
        block_recipients(audience, blocks, page_ids, user_ids, prepared.authz)
    end
  end

  # Those who can see a changed page, with the blocks they can see; `user_ids` also with none.
  defp block_recipients(audience, blocks, page_ids, user_ids, resources) do
    {answers, audience} = block_answers(audience, blocks, resources)

    visible =
      for block <- blocks,
          user_id <- block_viewers(audience, answers[block.id]),
          reduce: %{} do
        visible -> Map.update(visible, user_id, MapSet.new([block.id]), &MapSet.put(&1, block.id))
      end

    recipients =
      visible
      |> Map.filter(fn {_user_id, ids} -> Enum.any?(page_ids, &MapSet.member?(ids, &1)) end)
      |> Map.merge(
        user_ids
        |> Enum.filter(&Map.has_key?(audience.users, &1))
        |> Map.new(&{&1, MapSet.new()}),
        fn _user_id, ids, _none -> ids end
      )

    {recipients, audience}
  end

  @doc """
  For the sidebar's changed pages (`Backend.PageSync.shared_changes/4`): the `blocks` online
  users can see with their capabilities on them, `%{defaults: %{account_type => [{block,
  mask}]}, users: %{user_id => [{block, mask}]}}`. A user sees their account type's, and in
  `users` the blocks where they see more: grants only add up.
  """
  def page_access(%__MODULE__{} = audience, blocks, resources) do
    {answers, audience} = block_answers(audience, blocks, resources)
    {Classes.visible(answers, blocks, Map.keys(audience.by_type)), audience}
  end

  # The online users who can see a conversation: those who can see its page, or as a page's
  # from its own bindings.
  defp viewers(audience, %Conversation{} = conversation, resources) do
    audience = load(audience)

    case Classes.describe(conversation, resources, audience.index) do
      nil ->
        {[], audience}

      described ->
        answers = Classes.evaluate([described], context(audience), resources)
        {block_viewers(audience, answers[described.block.id]), audience}
    end
  end

  defp block_viewers(audience, answer) do
    from_defaults =
      for {type, mask} <- answer.default,
          Capabilities.includes?(mask, :view),
          user_id <- Map.get(audience.by_type, type, []),
          not Map.has_key?(answer.own, user_id),
          do: user_id

    from_own = for {user_id, mask} <- answer.own, Capabilities.includes?(mask, :view), do: user_id
    from_defaults ++ from_own
  end

  # Every online user's capabilities on `blocks` (`Backend.Authz.Classes`).
  defp block_answers(audience, blocks, resources) do
    audience = load(audience)
    described = Enum.map(blocks, &Classes.describe(&1, resources, audience.index))
    {Classes.evaluate(described, context(audience), resources), audience}
  end

  @doc """
  What answering the online users needs of them (`Backend.Authz.Classes.context/1`), loaded:
  who they are, by account type and group.
  """
  def context(%__MODULE__{} = audience),
    do: %{principals: audience.principals, by_type: audience.by_type, by_group: audience.by_group}
end
