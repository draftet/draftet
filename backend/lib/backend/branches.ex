defmodule Backend.Branches do
  @moduledoc """
  Branch pages: a copy of a page edited on its own, then merged back into the original with the
  three-way merge (`Backend.PageMerge`).

  - **The copy** is a normal page whose `parent_id` is the original but which isn't in the
    original's `children`. Permissions come from the original that way, and walks of the original's
    subtree skip it (`branch_page_ids/1`). Its blocks get new ids (`Branch.block_ids`) and fresh
    text states without history. Child pages and tables aren't copied; the copy's `children` keep
    their ids, so they show as the originals.
  - **Base** is the original's blocks as the page reads when the branch was created, or last
    updated from main.
  - **Merging** compares base, the original now (main) and the copy now (mapped back to original
    ids). Without conflicts the result is written to the original as one transaction by the
    merging user and the copy is archived; otherwise the conflicts are returned. Blocks created in
    the copy move into the original.
  - **Updating from main** is the same merge the other way, written to the copy. Base becomes the
    original as it reads then.

  Moving or removing child pages and tables inside a copy doesn't carry over: the merge leaves
  them where main has them.

  Merging and updating lock both pages' blocks for their transaction, so edits made meanwhile wait
  and apply on top of the result. A preview's `version` passed as `version:` makes them refuse
  with `:stale` if either page changed since.
  """

  import Ecto.Query

  alias Backend.{Activities, Events, PageHistory, PageMerge, PageWrites, Realtime, Repo, TextCrdt}
  alias Backend.Blocks.Block
  alias Backend.Branches.Branch
  alias Backend.PageMerge.Conflict
  alias Backend.Workspaces.HistorySettings

  @structural_types [:page, :table, :conversation, :agent, :app, :table_view]
  @device_id "branches"
  @offline_device_id "offline-merge"
  @lock_attempts 20
  @lock_retry_ms 100

  @doc "Copies `page` into a new, hidden branch page by `user`; `kind` `agent` for an agent's suggestions."
  def create!(user, %Block{} = page, name, kind \\ "manual") do
    Events.transaction(fn ->
      blocks = page.workspace_id |> page_blocks(page.id) |> Enum.map(&{&1.id, content(&1)})
      base = Map.new(blocks)
      insert_copy!(user, page, blocks, %Branch{name: name, base: base, kind: kind})
    end)
    |> announce()
    |> then(fn {:ok, branch} -> branch end)
  end

  # Inserts `blocks` (`[{id, content}]` in page order, the page first) as the copy of `page`, with
  # new ids, and `branch` for them.
  defp insert_copy!(user, page, blocks, %Branch{} = branch) do
    block_ids = Map.new(blocks, fn {id, _content} -> {id, Ecto.UUID.generate()} end)
    settings = HistorySettings.for_workspace(page.workspace_id)

    # In page order, so each parent is inserted before its children.
    for {id, content} <- blocks do
      {:ok, text} = TextCrdt.spans_update(nil, content["text_spans"] || [])
      {:ok, text_fields} = TextCrdt.merge(nil, text, settings)
      parent_id = if id == page.id, do: page.id, else: copy_id(block_ids, content["parent_id"])

      Repo.insert!(
        Block.system_changeset(
          %Block{},
          Map.merge(text_fields, %{
            id: block_ids[id],
            workspace_id: page.workspace_id,
            space_id: page.space_id,
            type: content["type"],
            alive: true,
            parent_id: parent_id,
            children: Enum.map(content["children"], &copy_id(block_ids, &1)),
            properties: content["properties"],
            created_by: user.id,
            updated_by: user.id
          })
        )
      )
    end

    branch =
      Repo.insert!(%{
        branch
        | workspace_id: page.workspace_id,
          page_id: page.id,
          branch_page_id: block_ids[page.id],
          created_by: user.id,
          block_ids: block_ids
      })

    Events.append!(page.workspace_id, "branch.created",
      actor_id: user.id,
      subject_type: "branch",
      subject_id: branch.id,
      data: %{
        "pageId" => page.id,
        "branchPageId" => branch.branch_page_id,
        "kind" => branch.kind
      }
    )

    branch
  end

  @doc """
  Merges a device's offline edits to `page` into it as `user`. `base` is the blocks the edits
  touched as the device last had them from the server, `result` the same blocks as it has them
  now, blocks it created included (`%{id => content}`, contents as `Activities.content/1`).

  Without conflicts the merged blocks are written as one transaction: `{:ok, :merged}`. With
  conflicts the page keeps its blocks, except child pages the device created, which can't
  conflict, and the device's version becomes an offline branch named `name`: `{:ok, branch}`.
  A retry with the same `client_merge_id` returns the first answer. Every existing block given
  has to belong to the page: `{:error, :outside_page}` otherwise.
  """
  def merge_offline(user, %Block{} = page, base, result, client_merge_id, name) do
    base = Map.new(base, fn {id, content} -> {id, without_nil_properties(content)} end)
    result = Map.new(result, fn {id, content} -> {id, without_nil_properties(content)} end)

    locked(fn ->
      key = Enum.join(["offline-merge", user.id, client_merge_id], ":")
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [key])

      cond do
        merged_before?(user, page, client_merge_id) ->
          :merged

        branch = Repo.get_by(Branch, created_by: user.id, client_merge_id: client_merge_id) ->
          branch

        true ->
          ids = Enum.uniq(Map.keys(base) ++ Map.keys(result))
          lock_blocks!(page.workspace_id, [page.id], ids)

          case Repo.get(Block, page.id) do
            %Block{alive: true} ->
              main = contents(page.workspace_id, page.id, ids)

              if outside_page?(page, main, ids), do: Repo.rollback(:outside_page)

              # Blocks erased since can't be merged; the device's version of them counts as new.
              base = Map.take(base, Map.keys(main))
              merge_offline(user, page, {base, main, result}, client_merge_id, name)

            _gone ->
              Repo.rollback(:page_gone)
          end
      end
    end)
    |> announce()
  end

  @doc """
  Preserves a device's offline edits to a page/row that was deleted or had pages disabled while
  offline by creating a standalone recovery page in the user's private space. Idempotent per
  `{user.id, client_merge_id}`.
  """
  def recover_offline(user, page_id, result, client_merge_id, name) do
    result = Map.new(result, fn {id, content} -> {id, without_nil_properties(content)} end)
    recovery_page_id = deterministic_recovery_id(user.id, client_merge_id)

    locked(fn ->
      key = Enum.join(["offline-merge", user.id, client_merge_id], ":")
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [key])

      case Repo.get(Block, recovery_page_id) do
        %Block{} = existing ->
          existing

        nil ->
          workspace = Backend.Workspaces.get_workspace!(user.workspace_id)
          space = Backend.Permissions.ensure_personal_space!(workspace, user.id)
          ordered = recovery_blocks(page_id, result, name)
          block_ids = recovery_block_ids(ordered, page_id, recovery_page_id)
          operations = recovery_operations(workspace.id, space.id, ordered, page_id, block_ids)
          write!(user, workspace.id, operations, client_transaction_id: client_merge_id)
          recovery_page = Repo.get!(Block, recovery_page_id)

          Backend.Events.after_commit(fn ->
            Backend.Notifications.Triggers.on_offline_recovery_created(user, recovery_page)
          end)

          recovery_page
      end
    end)
  end

  defp deterministic_recovery_id(user_id, client_merge_id) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(:sha256, "offline-recovery:#{user_id}:#{client_merge_id}")

    Ecto.UUID.load!(<<a::48, 4::4, b::12, 2::2, c::62>>)
  end

  defp recovery_blocks(page_id, result, name) do
    root_content =
      case Map.get(result, page_id) do
        %{} = content ->
          content

        nil ->
          child_ids =
            result
            |> Enum.filter(fn {_id, c} -> c["alive"] != false and c["parent_id"] == page_id end)
            |> Enum.map(&elem(&1, 0))

          %{
            "type" => "page",
            "alive" => true,
            "parent_id" => nil,
            "children" => child_ids,
            "properties" => %{},
            "text_spans" => [%{"insert" => ""}]
          }
      end

    original_title =
      (root_content["text_spans"] || [])
      |> Enum.map_join("", &Map.get(&1, "insert", ""))
      |> String.trim()

    recovery_title =
      cond do
        original_title != "" -> "Recovered: #{original_title}"
        is_binary(name) and name != "" -> "Recovered: #{name}"
        true -> "Recovered offline changes"
      end
      |> String.slice(0, 200)

    normalized_root = %{
      root_content
      | "type" => "page",
        "alive" => true,
        "parent_id" => nil,
        "text_spans" => [%{"insert" => recovery_title}]
    }

    normalized_result = Map.put(result, page_id, normalized_root)

    PageHistory.in_page_order(page_id, normalized_result)
    |> Enum.filter(fn {id, content} ->
      content["alive"] != false and
        (id == page_id or String.to_existing_atom(content["type"]) not in @structural_types)
    end)
  end

  defp recovery_block_ids(ordered, page_id, recovery_page_id) do
    Map.new(ordered, fn {id, _content} ->
      {id, if(id == page_id, do: recovery_page_id, else: Ecto.UUID.generate())}
    end)
  end

  defp recovery_operations(workspace_id, space_id, ordered, page_id, block_ids) do
    recovery_page_id = Map.fetch!(block_ids, page_id)

    set_ops =
      Enum.map(ordered, fn {id, content} ->
        new_id = Map.fetch!(block_ids, id)
        {:ok, text} = TextCrdt.spans_update(nil, content["text_spans"] || [])
        parent_id = if id == page_id, do: nil, else: Map.get(block_ids, content["parent_id"])

        children =
          (content["children"] || [])
          |> Enum.map(&Map.get(block_ids, &1))
          |> Enum.reject(&is_nil/1)

        %{
          "command" => "set",
          "pointer" => %{"table" => "block", "id" => new_id, "workspaceId" => workspace_id},
          "path" => [],
          "args" => %{
            "id" => new_id,
            "type" => content["type"],
            "workspace_id" => workspace_id,
            "space_id" => space_id,
            "parent_id" => parent_id,
            "alive" => true,
            "children" => children,
            "properties" => content["properties"] || %{},
            "textState" => Base.encode64(text)
          }
        }
      end)

    sidebar_op = %{
      "command" => "sidebarAddPrivatePage",
      "pointer" => %{"table" => "sidebar", "id" => workspace_id, "workspaceId" => workspace_id},
      "path" => [],
      "args" => %{"pageBlockId" => recovery_page_id}
    }

    set_ops ++ [sidebar_op]
  end

  defp merge_offline(user, page, {base, main, result}, client_merge_id, name) do
    # Whole versions, so the device's lists drop child pages the same way a copy's do.
    full_base = Map.merge(main, base)
    full_result = Map.merge(main, result)
    {merged, conflicts} = PageMerge.merge(strip(full_base), main, strip(full_result))

    if conflicts == [] do
      operations = PageWrites.operations(page.workspace_id, changed(merged, main))
      write!(user, page.workspace_id, operations, client_transaction_id: client_merge_id)
      :merged
    else
      create_child_pages!(user, page, strip(full_base), main, result)

      copy =
        page.id
        |> PageHistory.in_page_order(full_result)
        |> Enum.reject(fn {id, content} ->
          id != page.id and String.to_existing_atom(content["type"]) in @structural_types
        end)

      branch =
        insert_copy!(user, page, copy, %Branch{
          name: name,
          kind: "offline",
          base: Map.take(full_base, Map.keys(main)),
          client_merge_id: client_merge_id
        })

      Backend.Events.after_commit(fn ->
        Backend.Notifications.Triggers.on_offline_branch_created(user, page, branch)
      end)

      branch
    end
  end

  # Child pages the device created go into the page right away; the branch's merge would leave
  # them out like any child page.
  defp create_child_pages!(user, page, base, main, result) do
    created =
      for {id, content} <- result,
          not Map.has_key?(main, id),
          String.to_existing_atom(content["type"]) in @structural_types,
          into: %{},
          # Their blocks come with their own merge.
          do: {id, %{content | "children" => []}}

    if created != %{} do
      lists =
        for {id, content} <- result,
            Map.has_key?(main, id),
            Enum.any?(content["children"], &Map.has_key?(created, &1)),
            into: %{} do
          children = with_created(base[id]["children"], content["children"], created)
          {id, %{base[id] | "children" => children}}
        end

      {merged, _conflicts} = PageMerge.merge(base, main, Map.merge(lists, created))
      operations = PageWrites.operations(page.workspace_id, changed(merged, main))
      write!(user, page.workspace_id, operations, [])
    end
  end

  # `children` as base had it, with each created block after the one it follows in `result`.
  defp with_created(children, result, created) do
    result
    |> Enum.filter(&Map.has_key?(created, &1))
    |> Enum.reduce(children, fn id, list ->
      previous =
        result
        |> Enum.take_while(&(&1 != id))
        |> Enum.reverse()
        |> Enum.find(&(&1 in list))

      case previous && Enum.find_index(list, &(&1 == previous)) do
        nil -> [id | list]
        index -> List.insert_at(list, index + 1, id)
      end
    end)
  end

  defp merged_before?(user, page, client_merge_id) do
    Repo.exists?(
      from t in Backend.Operations.Transaction,
        where:
          t.workspace_id == ^page.workspace_id and t.actor_id == ^user.id and
            t.device_id == @offline_device_id and t.client_transaction_id == ^client_merge_id
    )
  end

  # Whether a given block exists but isn't in the page: not listed in it, and not below one of
  # its blocks (deleted blocks keep their parent).
  defp outside_page?(page, main, ids) do
    existing = Map.take(main, ids)
    inside = MapSet.new(page_blocks(page.workspace_id, page.id), & &1.id)

    inside =
      Stream.iterate(inside, fn inside ->
        for {id, content} <- existing,
            MapSet.member?(inside, content["parent_id"]),
            into: inside,
            do: id
      end)
      |> Stream.chunk_every(2, 1)
      |> Enum.find(fn [before, after_round] -> before == after_round end)
      |> hd()

    Enum.any?(Map.keys(existing), &(not MapSet.member?(inside, &1)))
  end

  def get(id) do
    Repo.get(Branch, id)
  rescue
    Ecto.Query.CastError -> nil
  end

  @doc "The page's open branches, newest first."
  def list_open(page_id) do
    Repo.all(
      from b in Branch,
        where: b.page_id == ^page_id and b.status == "open",
        order_by: [desc: b.inserted_at, desc: b.id],
        preload: [:creator]
    )
  end

  @doc "The branch whose copy `page_id` is, if any."
  def for_branch_page(page_id), do: Repo.get_by(Branch, branch_page_id: page_id)

  @doc "A query for the ids of all branch pages in a workspace, which page listings leave out."
  def branch_page_ids(workspace_id),
    do: from(b in Branch, where: b.workspace_id == ^workspace_id, select: b.branch_page_id)

  @doc """
  Merges the copy's changes into the original as `user`. Returns `{:ok, branch}` once merged, or
  `{:conflicts, conflicts, blocks}` with the unresolved conflicts (main: the original's value,
  branch: the copy's) and the merged page in page order, leaving everything unchanged.
  """
  def merge(user, %Branch{} = branch, resolutions \\ %{}, opts \\ []) do
    locked(fn ->
      branch = lock!(branch)
      lock_pages!(branch)
      {result, conflicts, main, version} = plan(branch, :merge, resolutions)
      check_version!(opts, version)

      if conflicts == [] do
        targets = changed(result, main)
        archive = PageWrites.operations(branch.workspace_id, %{branch.branch_page_id => nil})
        operations = PageWrites.operations(branch.workspace_id, targets) ++ archive
        write!(user, branch, operations)
        branch |> Ecto.Changeset.change(status: "merged") |> Repo.update!()
      else
        {:conflicts, conflicts, PageHistory.in_page_order(branch.page_id, result)}
      end
    end)
    |> announce()
  end

  @doc """
  Brings the original's changes since base into the copy as `user`, the same way. Conflicts and
  resolutions are named as for `merge/3`: main is the original, branch the copy.
  """
  def update_from_main(user, %Branch{} = branch, resolutions \\ %{}, opts \\ []) do
    locked(fn ->
      branch = lock!(branch)
      lock_pages!(branch)
      {result, conflicts, copy, version} = plan(branch, :update, resolutions)
      check_version!(opts, version)

      if conflicts == [] do
        block_ids = Map.merge(new_copy_ids(result, copy), branch.block_ids)
        to_copy = fn id -> copy_id(block_ids, id) end

        targets =
          for {id, content} <- changed(result, copy), into: %{} do
            content = %{
              content
              | "children" => Enum.map(content["children"], to_copy),
                "parent_id" =>
                  if(id == branch.page_id,
                    do: branch.page_id,
                    else: to_copy.(content["parent_id"])
                  )
            }

            {to_copy.(id), content}
          end

        write!(user, branch, PageWrites.operations(branch.workspace_id, targets))
        blocks = page_blocks(branch.workspace_id, branch.page_id)

        branch
        |> Ecto.Changeset.change(
          base: Map.new(blocks, &{&1.id, content(&1)}),
          block_ids: block_ids
        )
        |> Repo.update!()
      else
        {:conflicts, conflicts, PageHistory.in_page_order(branch.page_id, result)}
      end
    end)
  end

  @doc """
  What merging (`:merge`) or updating from main (`:update`) with `resolutions` would do, without
  doing it: the merged page in page order, the unresolved conflicts, and the changes to the side
  written to (the original when merging, the copy when updating), in original ids. Each change is
  `%{block_id, kind: :created | :changed | :deleted, before, after, after_id}`, in page order with
  deleted blocks last. `after_id` places a deleted block where it was: after that block of the
  merged page (`nil` for right after the title), or after the deleted block before it. `version`
  identifies both pages as read, for `merge/4` and `update_from_main/4`.
  """
  def preview(%Branch{} = branch, action, resolutions \\ %{}) when action in [:merge, :update] do
    {result, conflicts, target, version} = plan(branch, action, resolutions)
    blocks = PageHistory.in_page_order(branch.page_id, result)
    order = blocks |> Enum.with_index() |> Map.new(fn {{id, _content}, index} -> {id, index} end)
    places = deleted_places(branch.page_id, target, order)

    changes =
      result
      |> changed(target)
      |> Enum.map(fn {id, after_content} -> change(id, target[id], after_content) end)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Map.put(&1, :after_id, if(&1.kind == :deleted, do: places[&1.block_id])))
      |> Enum.sort_by(&{Map.get(order, &1.block_id, map_size(order)), &1.block_id})

    %{blocks: blocks, conflicts: conflicts, changes: changes, version: version}
  end

  # For each block of `target` not in the merged page, the block it reads after in `target`.
  defp deleted_places(page_id, target, order) do
    {places, _previous} =
      page_id
      |> PageHistory.in_page_order(target)
      |> Enum.reduce({%{}, nil}, fn
        {^page_id, _content}, acc ->
          acc

        {_id, %{"alive" => false}}, acc ->
          acc

        {id, _content}, {places, previous} ->
          if Map.has_key?(order, id),
            do: {places, id},
            else: {Map.put(places, id, previous), id}
      end)

    places
  end

  # Deleted blocks that stay deleted, or never showed, aren't a visible change.
  defp change(_id, nil, %{"alive" => false}), do: nil
  defp change(_id, %{"alive" => false}, %{"alive" => false}), do: nil

  defp change(id, before, after_content) do
    kind =
      cond do
        is_nil(before) or not before["alive"] -> :created
        not after_content["alive"] -> :deleted
        true -> :changed
      end

    %{
      block_id: id,
      kind: kind,
      before: if(kind == :created, do: nil, else: before),
      after: after_content
    }
  end

  # The merged blocks, the unresolved conflicts (main: the original's value, branch: the copy's)
  # and the current blocks of the side written to, all in original ids.
  defp plan(branch, :merge, resolutions) do
    {base, main, copy} = versions = versions(branch)
    {result, conflicts} = PageMerge.merge(base, main, strip(copy), resolutions)
    {result, conflicts, main, version(versions)}
  end

  # Merged into the copy, so the copy is the side that's kept.
  defp plan(branch, :update, resolutions) do
    {base, main, copy} = versions = versions(branch)
    {result, conflicts} = PageMerge.merge(base, copy, strip(main), swap(resolutions))
    conflicts = Enum.map(conflicts, &%{&1 | main: &1.branch, branch: &1.main})
    {result, conflicts, copy, version(versions)}
  end

  # What a merge is computed from, as a short string; it changes when either page does.
  defp version(versions) do
    :crypto.hash(:sha256, :erlang.term_to_binary(versions, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  defp check_version!(opts, version) do
    case Keyword.get(opts, :version) do
      nil -> :ok
      ^version -> :ok
      _other -> Repo.rollback(:stale)
    end
  end

  @doc "Closes the branch without merging and archives its copy."
  def close(user, %Branch{} = branch) do
    Events.transaction(fn ->
      branch = lock!(branch)
      operations = PageWrites.operations(branch.workspace_id, %{branch.branch_page_id => nil})
      write!(user, branch, operations)
      branch |> Ecto.Changeset.change(status: "closed") |> Repo.update!()
    end)
    |> unwrap()
    |> announce()
  end

  @doc """
  A page's blocks as it reads, in page order: the page block and the alive blocks in its
  `children`, down to (not into) child pages, databases and tables, which are left out.
  """
  def page_blocks(workspace_id, page_id) do
    case Repo.get_by(Block, id: page_id, workspace_id: workspace_id) do
      nil -> []
      page -> [page | listed_blocks(workspace_id, [page])] |> in_page_order(page.id)
    end
  end

  # The alive, non-structural blocks listed below `parents`, one depth at a time.
  defp listed_blocks(workspace_id, parents, seen \\ MapSet.new()) do
    seen = Enum.reduce(parents, seen, &MapSet.put(&2, &1.id))
    ids = parents |> Enum.flat_map(& &1.children) |> Enum.reject(&MapSet.member?(seen, &1))

    case ids do
      [] ->
        []

      ids ->
        blocks =
          Repo.all(
            from b in Block,
              where:
                b.workspace_id == ^workspace_id and b.id in ^ids and b.alive == true and
                  b.type not in ^@structural_types
          )

        blocks ++ listed_blocks(workspace_id, blocks, seen)
    end
  end

  defp in_page_order(blocks, root_id) do
    by_id = Map.new(blocks, &{&1.id, &1})

    {ordered, _seen} = in_page_order(root_id, by_id, MapSet.new())
    ordered
  end

  defp in_page_order(id, by_id, seen) do
    case by_id[id] do
      nil ->
        {[], seen}

      block ->
        if MapSet.member?(seen, id) do
          {[], seen}
        else
          {children, seen} =
            Enum.flat_map_reduce(
              block.children,
              MapSet.put(seen, id),
              &in_page_order(&1, by_id, &2)
            )

          {[block | children], seen}
        end
    end
  end

  # Base, the original now and the copy now in original ids. Both hold every block base holds,
  # deleted ones included, since a block left out counts as unchanged.
  defp versions(branch) do
    base = branch.base
    original = Map.keys(base) -- [branch.page_id]
    main = contents(branch.workspace_id, branch.page_id, original)

    to_original = Map.new(branch.block_ids, fn {original, copy} -> {copy, original} end)
    copies = original |> Enum.map(&branch.block_ids[&1]) |> Enum.reject(&is_nil/1)
    copy = contents(branch.workspace_id, branch.branch_page_id, copies)
    back = fn id -> Map.get(to_original, id, id) end

    copy =
      for {id, content} <- copy, into: %{} do
        parent_id =
          if id == branch.branch_page_id,
            do: base[branch.page_id]["parent_id"],
            else: back.(content["parent_id"])

        {back.(id),
         %{content | "parent_id" => parent_id, "children" => Enum.map(content["children"], back)}}
      end

    # Base blocks erased since can't be merged.
    base =
      base
      |> Map.take(Map.keys(main))
      |> Map.new(fn {id, content} -> {id, without_nil_properties(content)} end)

    {strip(base), main, copy}
  end

  # The page as it reads plus the given blocks, whatever their state.
  defp contents(workspace_id, page_id, ids) do
    blocks = page_blocks(workspace_id, page_id)
    known = MapSet.new(blocks, & &1.id)
    missing = Enum.reject(ids, &MapSet.member?(known, &1))

    (blocks ++
       Repo.all(from b in Block, where: b.workspace_id == ^workspace_id and b.id in ^missing))
    |> Map.new(&{&1.id, content(&1)})
  end

  # A property set to nil is the same as one not set; copies store them without the nil keys, so
  # comparing them as stored would count that as a change.
  defp content(block), do: block |> Activities.content() |> without_nil_properties()

  defp without_nil_properties(content),
    do:
      Map.update!(
        content,
        "properties",
        &Map.reject(&1 || %{}, fn {_key, value} -> is_nil(value) end)
      )

  # Child pages and tables aren't in the versions; dropped from a side's lists, the merge keeps
  # them where main has them instead of following that side.
  defp strip(version) do
    Map.new(version, fn {id, content} ->
      {id,
       Map.update!(content, "children", fn children ->
         Enum.filter(children, &Map.has_key?(version, &1))
       end)}
    end)
  end

  defp changed(result, current),
    do: for({id, content} <- result, current[id] != content, into: %{}, do: {id, content})

  # Copy ids for blocks the original created since base.
  defp new_copy_ids(result, copy) do
    for {id, _content} <- result,
        not Map.has_key?(copy, id),
        into: %{},
        do: {id, Ecto.UUID.generate()}
  end

  defp copy_id(block_ids, id), do: Map.get(block_ids, id, id)

  defp swap(resolutions) do
    Map.new(resolutions, fn
      {key, :main} -> {key, :branch}
      {key, :branch} -> {key, :main}
      other -> other
    end)
  end

  defp write!(user, %Branch{} = branch, operations),
    do: write!(user, branch.workspace_id, operations, [])

  defp write!(user, workspace_id, operations, opts) do
    device_id = if opts[:client_transaction_id], do: @offline_device_id, else: @device_id

    case PageWrites.submit(user, workspace_id, operations, device_id, opts) do
      {:ok, _transaction} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp lock!(branch) do
    case Repo.one(
           from b in Branch, where: b.id == ^branch.id and b.status == "open", lock: "FOR UPDATE"
         ) do
      nil -> Repo.rollback(:not_open)
      branch -> branch
    end
  end

  # Runs `fun` in a transaction, starting over after a moment when `lock_pages!/1` finds a block
  # locked by another transaction, so it never waits while holding locks of its own. Postgres
  # releases the locks with the transaction, however it ends.
  defp locked(fun, attempt \\ 1) do
    fun |> Events.transaction() |> unwrap()
  rescue
    error in Postgrex.Error ->
      cond do
        error.postgres[:code] != :lock_not_available ->
          reraise error, __STACKTRACE__

        attempt >= @lock_attempts ->
          {:error, :busy}

        true ->
          Process.sleep(@lock_retry_ms)
          locked(fun, attempt + 1)
      end
  end

  # Locks the blocks a merge reads and may write: the pages as they read and the given blocks.
  # Pages can gain blocks until their parents are locked, so it repeats until nothing new turns
  # up.
  defp lock_pages!(branch) do
    lock_blocks!(
      branch.workspace_id,
      [branch.page_id, branch.branch_page_id],
      Map.keys(branch.base) ++ Map.values(branch.block_ids)
    )
  end

  defp lock_blocks!(workspace_id, page_ids, ids, locked \\ MapSet.new()) do
    new =
      page_ids
      |> Enum.flat_map(&page_blocks(workspace_id, &1))
      |> Enum.map(& &1.id)
      |> Enum.concat(ids)
      |> Enum.reject(&MapSet.member?(locked, &1))
      |> Enum.uniq()
      |> Enum.sort()

    if new != [] do
      Repo.all(
        from b in Block,
          where: b.workspace_id == ^workspace_id and b.id in ^new,
          order_by: b.id,
          lock: "FOR UPDATE NOWAIT",
          select: b.id
      )

      lock_blocks!(workspace_id, page_ids, [], MapSet.union(locked, MapSet.new(new)))
    end
  end

  # Once committed, a branch created, merged or closed changes its original's list of branches.
  defp announce({:ok, %Branch{} = branch} = result) do
    Realtime.broadcast_branches_changed(branch)
    if branch.status != "open", do: Backend.Agents.branch_reviewed(branch)
    result
  end

  defp announce(result), do: result

  defp unwrap({:ok, {:conflicts, conflicts, blocks}}), do: {:conflicts, conflicts, blocks}
  defp unwrap({:ok, value}), do: {:ok, value}
  defp unwrap({:error, reason}), do: {:error, reason}

  @doc false
  def conflict_field(%Conflict{field: {:property, key}}), do: "property:" <> key
  def conflict_field(%Conflict{field: field}), do: Atom.to_string(field)
end
