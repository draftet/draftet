defmodule Backend.Sidebar do
  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.Accounts.WorkspaceUser
  alias Backend.Authz
  alias Backend.Permissions.{Capabilities, Group, GroupMembership, RoleBinding, Space}
  alias Backend.Repo
  alias Backend.Sidebar.{Item, LastOpenedPage, Section}

  @structural_types [:page, :table, :conversation, :agent, :app]

  def list_for_user(workspace, user) do
    ensure_private_section!(workspace, user)
    ensure_favorites_section!(workspace, user)

    sections =
      Repo.all(
        from section in Section,
          where: section.workspace_id == ^workspace.id and section.user_id == ^user.id,
          order_by: [asc: section.rank, asc: section.id],
          preload: [items: ^items_query()]
      )

    %{
      sections: sections,
      spaces: visible_spaces(workspace, user),
      shared_pages: shared_with_user(workspace, user),
      recent: recent_pages(workspace, user)
    }
  end

  def record_page_opened!(workspace, user, page_block_id, opened_at, device_id \\ nil) do
    page = structural_block!(workspace, page_block_id)
    now = DateTime.utc_now()

    Repo.insert(
      LastOpenedPage.changeset(%LastOpenedPage{}, %{
        user_id: user.id,
        workspace_id: workspace.id,
        page_block_id: page.id,
        last_opened_at: opened_at,
        device_id: device_id
      }),
      on_conflict: :nothing,
      conflict_target: [:user_id, :workspace_id, :page_block_id]
    )

    Repo.update_all(
      from(opened in LastOpenedPage,
        where:
          opened.user_id == ^user.id and opened.workspace_id == ^workspace.id and
            opened.page_block_id == ^page.id and opened.last_opened_at < ^opened_at
      ),
      set: [last_opened_at: opened_at, device_id: device_id, updated_at: now]
    )

    :ok
  end

  def add_page_to_private!(workspace, user, page_block_id, attrs \\ %{}) do
    page = structural_block!(workspace, page_block_id)

    space = Repo.get!(Space, page.space_id)

    unless space.kind == "personal" and space.owner_user_id == user.id do
      raise ArgumentError, "only personally owned pages belong in the private sidebar"
    end

    section = ensure_private_section!(workspace, user)
    now = DateTime.utc_now()

    rank = Map.get_lazy(attrs, "rank", fn -> next_rank(max_rank(section.id)) end)
    item_id = Map.get(attrs, "itemId") || Map.get(attrs, "id") || Ecto.UUID.generate()

    Repo.insert!(
      Item.changeset(%Item{}, %{
        id: item_id,
        section_id: section.id,
        page_block_id: page.id,
        rank: rank,
        added_at: now
      }),
      on_conflict: [
        set: [
          rank: rank,
          updated_at: now
        ]
      ],
      conflict_target: [:section_id, :page_block_id]
    )

    list_for_user(workspace, user)
  end

  @doc "Pins a page the user can see to their Favorites, or moves it there if it's pinned."
  def add_favorite!(workspace, user, page_block_id, attrs \\ %{}) do
    page = structural_block!(workspace, page_block_id)
    section = ensure_favorites_section!(workspace, user)
    now = DateTime.utc_now()
    rank = Map.get_lazy(attrs, "rank", fn -> next_rank(max_rank(section.id)) end)
    item_id = Map.get(attrs, "itemId") || Ecto.UUID.generate()

    Repo.insert!(
      Item.changeset(%Item{}, %{
        id: item_id,
        section_id: section.id,
        page_block_id: page.id,
        rank: rank,
        added_at: now
      }),
      on_conflict: [set: [rank: rank, updated_at: now]],
      conflict_target: [:section_id, :page_block_id]
    )
  end

  @layout_keys_max 500

  @doc """
  The order of the user's sidebar sections and the ones they hid, as keys the client gives its
  sections (`tasks`, `favorites`, `space:<id>`, …). Keys it doesn't know are kept, so a space
  that comes back keeps its place.
  """
  def set_layout!(user, %{"order" => order, "hidden" => hidden})
      when is_list(order) and is_list(hidden) do
    unless Enum.all?(order ++ hidden, &(is_binary(&1) and byte_size(&1) <= 100)) and
             length(order) + length(hidden) <= @layout_keys_max do
      raise ArgumentError, "a sidebar layout is two lists of section keys"
    end

    user
    |> Ecto.Changeset.change(sidebar_layout: %{"order" => order, "hidden" => Enum.uniq(hidden)})
    |> Repo.update!()
  end

  def set_layout!(_user, _layout),
    do: raise(ArgumentError, "a sidebar layout is two lists of section keys")

  def move_item!(workspace, user, item_id, rank) when is_binary(rank) do
    item = item_for_user!(workspace, user, item_id)

    item
    |> Item.changeset(%{rank: rank})
    |> Repo.update!()
  end

  def remove_item!(workspace, user, item_id) do
    item = item_for_user!(workspace, user, item_id)
    Repo.delete!(item)
  end

  defp item_for_user!(workspace, user, item_id) do
    section_ids =
      Repo.all(
        from section in Section,
          where: section.workspace_id == ^workspace.id and section.user_id == ^user.id,
          select: section.id
      )

    Repo.one!(
      from item in Item,
        where: item.id == ^item_id and item.section_id in ^section_ids,
        limit: 1
    )
  end

  def ensure_private_section!(workspace, user) do
    Repo.get_by(Section, workspace_id: workspace.id, user_id: user.id, kind: "private") ||
      Repo.insert!(
        Section.changeset(%Section{}, %{
          workspace_id: workspace.id,
          user_id: user.id,
          kind: "private",
          title: "Private",
          rank: "a0",
          collapsed: false
        })
      )
  end

  def ensure_favorites_section!(workspace, user) do
    Repo.get_by(Section, workspace_id: workspace.id, user_id: user.id, kind: "favorites") ||
      Repo.insert!(
        Section.changeset(%Section{}, %{
          workspace_id: workspace.id,
          user_id: user.id,
          kind: "favorites",
          title: "Favorites",
          rank: "a1",
          collapsed: false
        })
      )
  end

  defp items_query do
    from item in Item,
      order_by: [asc: item.rank, asc: item.id],
      preload: [:page]
  end

  defp recent_pages(workspace, user, limit \\ 20) do
    Repo.all(
      from opened in LastOpenedPage,
        # Deleted pages leave the list.
        join: page in assoc(opened, :page),
        where:
          opened.workspace_id == ^workspace.id and opened.user_id == ^user.id and page.alive and
            opened.page_block_id not in subquery(Backend.Branches.branch_page_ids(workspace.id)),
        order_by: [desc: opened.last_opened_at, asc: opened.page_block_id],
        limit: ^limit,
        preload: [:page]
    )
  end

  defp visible_spaces(workspace, user) do
    Repo.all(
      from space in Space,
        where: space.workspace_id == ^workspace.id and space.kind == "shared",
        order_by: [asc: space.name, asc: space.id]
    )
    |> Enum.filter(&Authz.can?(user, :view, &1))
    |> Enum.map(&%{space: &1, pages: space_roots(&1)})
  end

  defp space_roots(space) do
    Repo.all(
      from block in Block,
        where:
          block.space_id == ^space.id and block.alive == true and is_nil(block.parent_id) and
            block.type in ^@structural_types,
        order_by: [asc: block.inserted_at, asc: block.id]
    )
  end

  defp shared_with_user(workspace, user) do
    membership =
      Repo.get_by(WorkspaceUser, workspace_id: workspace.id, id: user.id, status: "active")

    if membership do
      group_ids =
        Repo.all(
          from group_membership in GroupMembership,
            join: group in Group,
            on: group.id == group_membership.group_id,
            where: group.workspace_id == ^workspace.id and group_membership.user_id == ^user.id,
            select: group.id
        )

      include_members = membership.account_type in ["owner", "member"]

      bindings =
        Repo.all(
          from binding in RoleBinding,
            where:
              binding.workspace_id == ^workspace.id and binding.scope_type == "resource" and
                ((binding.principal_type == "user" and binding.principal_id == ^user.id) or
                   (binding.principal_type == "group" and binding.principal_id in ^group_ids) or
                   (^include_members and binding.principal_type == "workspace_members" and
                      binding.principal_id == ^workspace.id)),
            preload: [:role]
        )

      resource_ids =
        bindings
        |> Enum.filter(&Capabilities.includes?(&1.role.capability_mask, :view))
        |> Enum.map(& &1.scope_id)
        |> Enum.uniq()

      candidates =
        Repo.all(
          from block in Block,
            join: space in Space,
            on: space.id == block.space_id,
            where:
              block.workspace_id == ^workspace.id and block.id in ^resource_ids and
                block.alive == true and block.type in ^@structural_types and
                (space.kind == "shared" or
                   (space.kind == "personal" and space.owner_user_id != ^user.id))
        )

      candidate_ids = MapSet.new(candidates, & &1.id)

      direct_pages =
        if candidates == [] do
          []
        else
          parents =
            ancestor_parents(workspace.id, Enum.map(candidates, & &1.parent_id))

          Enum.reject(candidates, &has_candidate_ancestor?(&1.parent_id, candidate_ids, parents))
        end

      Enum.uniq_by(direct_pages, & &1.id)
    else
      []
    end
  end

  defp ancestor_parents(workspace_id, ids, known \\ %{}) do
    pending =
      ids
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(known, &1))

    if pending == [] do
      known
    else
      fetched =
        Repo.all(
          from block in Block,
            where: block.workspace_id == ^workspace_id and block.id in ^pending,
            select: {block.id, block.parent_id}
        )
        |> Map.new()

      known =
        pending
        |> Map.new(&{&1, nil})
        |> Map.merge(fetched)
        |> Map.merge(known)

      ancestor_parents(workspace_id, Map.values(fetched), known)
    end
  end

  defp has_candidate_ancestor?(parent_id, candidate_ids, parents),
    do: has_candidate_ancestor?(parent_id, candidate_ids, parents, MapSet.new())

  defp has_candidate_ancestor?(nil, _candidate_ids, _parents, _seen), do: false

  defp has_candidate_ancestor?(parent_id, candidate_ids, parents, seen) do
    MapSet.member?(candidate_ids, parent_id) or
      (not MapSet.member?(seen, parent_id) and
         has_candidate_ancestor?(
           Map.get(parents, parent_id),
           candidate_ids,
           parents,
           MapSet.put(seen, parent_id)
         ))
  end

  defp next_rank(nil), do: "a0"

  defp next_rank(rank) do
    case Integer.parse(String.trim_leading(rank, "a")) do
      {value, ""} -> "a#{value + 1}"
      _ -> "#{rank}z"
    end
  end

  defp max_rank(section_id) do
    Repo.one(
      from item in Item,
        where: item.section_id == ^section_id,
        select: max(item.rank)
    )
  end

  defp structural_block!(workspace, block_id) do
    Repo.one!(
      from block in Block,
        where:
          block.id == ^block_id and block.workspace_id == ^workspace.id and
            block.type in ^@structural_types
    )
  end
end
