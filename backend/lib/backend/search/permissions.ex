defmodule Backend.Search.Permissions do
  @moduledoc """
  Computes structural permission pre-filters for search engines (without storing user/group ACLs
  in the search index) and performs final authoritative `Backend.Authz` verification and
  authorized `parentTitle` resolution on hits.
  """

  import Ecto.Query

  alias Backend.Accounts.WorkspaceUser
  alias Backend.Apps.App
  alias Backend.Authz
  alias Backend.Blocks.Block
  alias Backend.Messages.Conversation
  alias Backend.Permissions.{Capabilities, RoleBinding, Space}
  alias Backend.Repo
  alias Backend.Tables.Row

  @max_depth 64

  def scope_for(%WorkspaceUser{} = user, workspace_id) do
    if user.workspace_id != workspace_id or user.status != "active" do
      empty_scope()
    else
      spaces =
        Repo.all(
          from s in Space,
            where: s.workspace_id == ^workspace_id
        )

      personal_space_ids =
        spaces
        |> Enum.filter(&(&1.kind == "personal" and &1.owner_user_id == user.id))
        |> Enum.map(& &1.id)

      owner_space_ids =
        if user.account_type == "owner" do
          shared_ids =
            spaces
            |> Enum.filter(&(&1.kind == "shared"))
            |> Enum.map(& &1.id)

          Enum.uniq(personal_space_ids ++ shared_ids)
        else
          personal_space_ids
        end

      owner_set = MapSet.new(owner_space_ids)

      bindings = user_view_bindings(user, workspace_id)

      edit_space_ids =
        bindings
        |> Enum.filter(fn b ->
          b.scope_type == "space" and
            not MapSet.member?(owner_set, b.scope_id) and
            Capabilities.includes?(b.capability_mask, :edit_content)
        end)
        |> Enum.map(& &1.scope_id)
        |> Enum.uniq()

      edit_space_set = MapSet.new(edit_space_ids)

      shared_space_ids =
        bindings
        |> Enum.filter(fn b ->
          b.scope_type == "space" and
            not MapSet.member?(owner_set, b.scope_id) and
            not MapSet.member?(edit_space_set, b.scope_id)
        end)
        |> Enum.map(& &1.scope_id)
        |> Enum.uniq()

      own_app_block_ids =
        if user.account_type == "app" do
          Repo.all(
            from a in App,
              where: a.workspace_id == ^workspace_id and a.id == ^user.id,
              select: a.block_id
          )
        else
          []
        end

      edit_subtree_ids =
        (own_app_block_ids ++
           (bindings
            |> Enum.filter(fn b ->
              b.scope_type == "resource" and
                b.applies_to_children == true and
                Capabilities.includes?(b.capability_mask, :edit_content)
            end)
            |> Enum.map(& &1.scope_id)))
        |> Enum.uniq()

      edit_subtree_set = MapSet.new(edit_subtree_ids)

      view_only_subtree_ids =
        bindings
        |> Enum.filter(fn b ->
          b.scope_type == "resource" and
            b.applies_to_children == true and
            not MapSet.member?(edit_subtree_set, b.scope_id)
        end)
        |> Enum.map(& &1.scope_id)
        |> Enum.uniq()

      {granted_app_subtree_ids, granted_subtree_ids} =
        split_below_app_ids(workspace_id, view_only_subtree_ids)

      granted_exact_ids =
        bindings
        |> Enum.filter(&(&1.scope_type == "resource" and &1.applies_to_children != true))
        |> Enum.map(& &1.scope_id)
        |> Enum.uniq()

      empty? =
        owner_space_ids == [] and
          edit_space_ids == [] and
          shared_space_ids == [] and
          edit_subtree_ids == [] and
          granted_subtree_ids == [] and
          granted_app_subtree_ids == [] and
          granted_exact_ids == []

      %{
        owner_space_ids: owner_space_ids,
        edit_space_ids: edit_space_ids,
        shared_space_ids: shared_space_ids,
        edit_subtree_ids: edit_subtree_ids,
        granted_subtree_ids: granted_subtree_ids,
        granted_app_subtree_ids: granted_app_subtree_ids,
        granted_exact_ids: granted_exact_ids,
        empty?: empty?
      }
    end
  end

  @doc """
  Authoritative defense-in-depth verification on search candidates using `Backend.Authz`.
  Ensures app-owned tables, trashed ancestors, deleted rows, and in-flight moves never leak,
  and computes `parentTitle` only when the user is authorized to view the parent.
  """
  def filter_authorized(%WorkspaceUser{} = user, workspace_id, candidates, limit)
      when is_list(candidates) and is_integer(limit) do
    if candidates == [] or limit <= 0 do
      []
    else
      resource_ids = candidates |> Enum.map(& &1.resource_id) |> Enum.uniq()

      row_entity_ids =
        candidates
        |> Enum.filter(&(&1.kind == "row"))
        |> Enum.map(& &1.entity_id)
        |> Enum.uniq()

      row_table_ids =
        candidates
        |> Enum.filter(&(&1.kind == "row"))
        |> Enum.map(&get_in(&1, [:metadata, "tableId"]))
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()

      all_block_ids = Enum.uniq(resource_ids ++ row_table_ids)

      blocks_by_id =
        Repo.all(
          from b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^all_block_ids
        )
        |> Map.new(&{&1.id, &1})

      alive_row_ids =
        if row_entity_ids == [] do
          MapSet.new()
        else
          Repo.all(
            from r in Row,
              where:
                r.workspace_id == ^workspace_id and r.id in ^row_entity_ids and r.alive == true,
              select: r.id
          )
          |> MapSet.new()
        end

      missing_resource_ids = Enum.reject(resource_ids, &Map.has_key?(blocks_by_id, &1))

      conversations_by_id =
        if missing_resource_ids == [] do
          %{}
        else
          Repo.all(
            from c in Conversation,
              where: c.workspace_id == ^workspace_id and c.id in ^missing_resource_ids
          )
          |> Map.new(&{&1.id, &1})
        end

      # Preload blocks, their ancestor chains, and Spaces in bulk to avoid N+1 Authz queries.
      alive_blocks = blocks_by_id |> Map.values() |> Enum.filter(& &1.alive)
      preloaded_cache = Authz.block_resources(alive_blocks)

      # Also collect parent blocks so we can authorize parentTitle without extra queries.
      parent_ids =
        alive_blocks
        |> Enum.map(& &1.parent_id)
        |> Enum.filter(&(is_binary(&1) and not Map.has_key?(blocks_by_id, &1)))
        |> Enum.uniq()

      extra_parents_by_id =
        if parent_ids == [] do
          %{}
        else
          Repo.all(
            from b in Block,
              where: b.workspace_id == ^workspace_id and b.id in ^parent_ids
          )
          |> Map.new(&{&1.id, &1})
        end

      all_blocks = Map.merge(blocks_by_id, extra_parents_by_id)

      preloaded_cache =
        if extra_parents_by_id == %{} do
          preloaded_cache
        else
          extra_alive = extra_parents_by_id |> Map.values() |> Enum.filter(& &1.alive)
          Map.merge(preloaded_cache, Authz.block_resources(extra_alive))
        end

      {results, _cache} =
        Authz.with_shared_cache(preloaded_cache, fn ->
          candidates
          |> Enum.reduce_while([], fn hit, acc ->
            if length(acc) >= limit do
              {:halt, acc}
            else
              case authorize_and_enrich_hit(
                     user,
                     hit,
                     all_blocks,
                     conversations_by_id,
                     alive_row_ids,
                     preloaded_cache
                   ) do
                {:ok, enriched} -> {:cont, [enriched | acc]}
                :deny -> {:cont, acc}
              end
            end
          end)
          |> Enum.reverse()
        end)

      results
    end
  end

  defp authorize_and_enrich_hit(
         user,
         hit,
         all_blocks,
         conversations_by_id,
         alive_row_ids,
         cache
       ) do
    cond do
      hit.kind == "row" and not MapSet.member?(alive_row_ids, hit.entity_id) ->
        :deny

      true ->
        case Map.get(all_blocks, hit.resource_id) do
          %Block{alive: true} = block ->
            if ancestors_alive?(block, cache) and Authz.can?(user, :view, block) do
              parent_title = authorized_parent_title(user, hit, block, all_blocks, cache)
              {:ok, put_parent_title(hit, parent_title)}
            else
              :deny
            end

          %Block{alive: false} ->
            :deny

          nil ->
            case Map.get(conversations_by_id, hit.resource_id) do
              %Conversation{} = conv ->
                if Authz.can_conversation?(user, :view, conv) do
                  parent_title = if hit.kind == "message", do: "Channel", else: nil
                  {:ok, put_parent_title(hit, parent_title)}
                else
                  :deny
                end

              nil ->
                :deny
            end
        end
    end
  end

  defp authorized_parent_title(_user, %{kind: "message"}, %Block{} = channel_block, _all, _cache) do
    nonempty(channel_block.text) || "Channel"
  end

  defp authorized_parent_title(user, %{kind: "row"} = hit, %Block{} = block, all_blocks, cache) do
    table_id = get_in(hit, [:metadata, "tableId"]) || block.parent_id

    if table_id == block.id do
      # Pageless row: `block` IS the table block, already authorized above.
      nonempty(block.text)
    else
      authorized_block_title(user, table_id, all_blocks, cache)
    end
  end

  defp authorized_parent_title(user, _hit, %Block{parent_id: parent_id}, all_blocks, cache)
       when is_binary(parent_id) do
    authorized_block_title(user, parent_id, all_blocks, cache)
  end

  defp authorized_parent_title(_user, _hit, _block, _all_blocks, _cache), do: nil

  defp authorized_block_title(user, block_id, all_blocks, cache) when is_binary(block_id) do
    case Map.get(all_blocks, block_id) || Map.get(cache, {:block, user.workspace_id, block_id}) do
      %Block{alive: true} = parent ->
        if ancestors_alive?(parent, cache) and Authz.can?(user, :view, parent) do
          nonempty(parent.text)
        else
          nil
        end

      _ ->
        nil
    end
  end

  defp authorized_block_title(_user, _block_id, _all_blocks, _cache), do: nil

  defp put_parent_title(hit, nil) do
    %{hit | metadata: Map.delete(hit.metadata || %{}, "parentTitle")}
  end

  defp put_parent_title(hit, title) when is_binary(title) do
    %{hit | metadata: Map.put(hit.metadata || %{}, "parentTitle", title)}
  end

  defp ancestors_alive?(%Block{alive: true} = block, cache) do
    do_ancestors_alive?(block.workspace_id, block.parent_id, cache, MapSet.new([block.id]), 0)
  end

  defp do_ancestors_alive?(_ws, nil, _cache, _seen, _depth), do: true
  defp do_ancestors_alive?(_ws, _parent_id, _cache, _seen, depth) when depth >= @max_depth,
    do: false

  defp do_ancestors_alive?(workspace_id, parent_id, cache, seen, depth) do
    if MapSet.member?(seen, parent_id) do
      false
    else
      parent =
        case Map.fetch(cache, {:block, workspace_id, parent_id}) do
          {:ok, value} ->
            value

          :error ->
            Repo.get_by(Block, id: parent_id, workspace_id: workspace_id)
        end

      case parent do
        %Block{alive: true, parent_id: next_parent_id} ->
          do_ancestors_alive?(
            workspace_id,
            next_parent_id,
            cache,
            MapSet.put(seen, parent_id),
            depth + 1
          )

        _ ->
          false
      end
    end
  end

  # Splits view-only resource subtree grant IDs into those strictly below an `:app` block
  # (e.g. an explicit share on an app-owned table) vs all others.
  defp split_below_app_ids(_workspace_id, []), do: {[], []}

  defp split_below_app_ids(workspace_id, ids) do
    ancestors = load_ancestors(workspace_id, ids, %{}, 0)

    Enum.split_with(ids, fn id ->
      has_strict_app_ancestor?(id, ancestors, MapSet.new(), 0)
    end)
  end

  defp load_ancestors(_ws, [], acc, _depth), do: acc
  defp load_ancestors(_ws, _ids, acc, depth) when depth >= @max_depth, do: acc

  defp load_ancestors(workspace_id, ids, acc, depth) do
    missing = Enum.reject(ids, &Map.has_key?(acc, &1))

    if missing == [] do
      acc
    else
      rows =
        Repo.all(
          from b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^missing,
            select: {b.id, b.type, b.parent_id}
        )

      acc = Enum.reduce(rows, acc, fn {id, type, pid}, m -> Map.put(m, id, {type, pid}) end)

      next_parents =
        rows
        |> Enum.map(&elem(&1, 2))
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()

      load_ancestors(workspace_id, next_parents, acc, depth + 1)
    end
  end

  defp has_strict_app_ancestor?(id, ancestors, seen, depth) do
    case Map.get(ancestors, id) do
      {_type, parent_id} when is_binary(parent_id) ->
        walk_for_app?(parent_id, ancestors, MapSet.put(seen, id), depth + 1)

      _ ->
        false
    end
  end

  defp walk_for_app?(_id, _ancestors, _seen, depth) when depth >= @max_depth, do: false

  defp walk_for_app?(id, ancestors, seen, depth) do
    if MapSet.member?(seen, id) do
      false
    else
      case Map.get(ancestors, id) do
        {:app, _parent_id} -> true
        {_type, nil} -> false
        {_type, parent_id} -> walk_for_app?(parent_id, ancestors, MapSet.put(seen, id), depth + 1)
        nil -> false
      end
    end
  end

  defp user_view_bindings(%WorkspaceUser{} = user, workspace_id) do
    Repo.all(
      from binding in RoleBinding,
        join: role in assoc(binding, :role),
        where:
          binding.workspace_id == ^workspace_id and
            ((binding.principal_type == "user" and binding.principal_id == ^user.id) or
               (binding.principal_type == "workspace_members" and
                  binding.principal_id == ^workspace_id and
                  ^user.account_type in ["owner", "member"]) or
               (binding.principal_type == "group" and
                  fragment(
                    "EXISTS (SELECT 1 FROM permission_group_memberships WHERE group_id = ? AND user_id = ?)",
                    binding.principal_id,
                    type(^user.id, :binary_id)
                  ))),
        select: %{
          scope_type: binding.scope_type,
          scope_id: binding.scope_id,
          applies_to_children: binding.applies_to_children,
          capability_mask: role.capability_mask
        }
    )
    |> Enum.filter(&Capabilities.includes?(&1.capability_mask, :view))
  end

  defp nonempty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp nonempty(_), do: nil

  defp empty_scope do
    %{
      owner_space_ids: [],
      edit_space_ids: [],
      shared_space_ids: [],
      edit_subtree_ids: [],
      granted_subtree_ids: [],
      granted_app_subtree_ids: [],
      granted_exact_ids: [],
      empty?: true
    }
  end
end
