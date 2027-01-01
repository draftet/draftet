defmodule Backend.PageWrites do
  @moduledoc """
  Writes blocks' target contents (as `Backend.Activities.content/1` gives them) as ordinary
  operations, submitted as one transaction by a user. Restores and merges use it, so others see
  the result live, it's in the update list and it can be restored itself.
  """

  import Ecto.Query

  alias Backend.{Activities, Authz, Blocks, Operations, Repo, TextCrdt, Workspaces}
  alias Backend.Blocks.Block

  @fields ~w(type alive parent_id children properties)

  @doc """
  The operations that turn the blocks into `targets` (`%{block_id => content}`; `nil`: the block
  shouldn't exist, so it's deleted if it does). Unchanged blocks give none.
  """
  def operations(workspace_id, targets) do
    blocks =
      Repo.all(
        from b in Block, where: b.workspace_id == ^workspace_id and b.id in ^Map.keys(targets)
      )
      |> Map.new(&{&1.id, &1})

    ancestor_parents = load_ancestor_parents(workspace_id, targets, blocks)
    targets = sanitize_target_children(workspace_id, targets, blocks, ancestor_parents)
    operations = Enum.map(targets, fn {id, target} -> operations(id, blocks[id], target) end)

    # Blocks that have to exist first (top-down so parents are inserted before children), then
    # detaches to root (depth 0), then reparenting ordered top-down in the target tree (so
    # nesting swaps never create a transient cycle even with partial targets), then other fields
    # (including exact children order), then text.
    sets =
      for(ops <- operations, {:set, id, op} <- ops, do: {id, op})
      |> Enum.sort_by(fn {id, _op} ->
        {target_depth(id, targets, blocks, ancestor_parents), id}
      end)
      |> Enum.map(&elem(&1, 1))

    detaches = for ops <- operations, {:detach, op} <- ops, do: op

    reparents =
      for(ops <- operations, {:reparent, id, op} <- ops, do: {id, op})
      |> Enum.sort_by(fn {id, _op} ->
        {target_depth(id, targets, blocks, ancestor_parents), id}
      end)
      |> Enum.map(&elem(&1, 1))

    updates = for ops <- operations, {:update, op} <- ops, do: op
    texts = for ops <- operations, {:text, op} <- ops, do: op

    sets ++ detaches ++ reparents ++ updates ++ texts
  end

  @doc """
  Submits `operations` as one transaction by `user`. `{:ok, :unchanged}` when there are none.
  `client_transaction_id:` makes a resubmission with the same id return the first transaction.
  `log: false` records no transaction (`Backend.Operations.submit!/3`).
  """
  def submit(user, workspace_id, operations, device_id, opts \\ [])
  def submit(_user, _workspace_id, [], _device_id, _opts), do: {:ok, :unchanged}

  def submit(user, workspace_id, operations, device_id, opts) do
    workspace = workspace!(workspace_id)

    payload = %{
      "workspaceId" => workspace.id,
      "requestId" => Ecto.UUID.generate(),
      "deviceId" => device_id,
      "transactions" => [
        %{
          "clientTransactionId" => opts[:client_transaction_id] || Ecto.UUID.generate(),
          "clientCreatedAt" => DateTime.to_iso8601(DateTime.utc_now()),
          "operations" => operations
        }
      ]
    }

    # `on_behalf_of`: an agent writing for a person may only change what both may change.
    # `authorized_by`: an agent writing where a person let it in a session: that person's access
    # counts instead of its own.
    if Keyword.has_key?(opts, :on_behalf_of) and is_nil(opts[:on_behalf_of]) do
      {:error, :forbidden}
    else
      authorizers = Enum.reject([opts[:authorized_by] || user, opts[:on_behalf_of]], &is_nil/1)

      submit_opts =
        Keyword.take(opts, [:log, :trigger_depth, :reuse_access]) ++
          [authorize: authorizers, workspace: workspace]

      case Operations.submit(payload, user, submit_opts) do
        {:ok, [transaction]} -> {:ok, transaction}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Whether `user` may make `operations`, as `submit/5` checks them: `:ok` or `{:error, reason}`."
  def authorize(user, workspace_id, operations, opts \\ []) do
    workspace = workspace!(workspace_id)

    Authz.authorize_transaction(user, workspace, %{"operations" => operations}, opts)
  end

  @doc """
  Applies `operations` by `user` in the current transaction, authorized as `submit/5` does them,
  for what follows in it to read (`Backend.Operations.apply_speculatively!/3`): `:ok` or
  `{:error, reason}`. Whoever calls it rolls them back.
  """
  def apply_speculatively(user, workspace_id, operations, opts \\ []) do
    workspace = workspace!(workspace_id)
    tx_payload = %{"operations" => operations}

    with :ok <- Authz.authorize_transaction(user, workspace, tx_payload, opts) do
      before_state = Authz.snapshot_for_transaction(workspace.id, tx_payload)
      Operations.apply_speculatively!(workspace.id, user, operations)
      Authz.verify_post_apply(user, workspace, before_state, tx_payload)
    end
  end

  # Kept across a function's calls (`Backend.Functions.Cache`).
  defp workspace!(workspace_id),
    do:
      Backend.Functions.Cache.fetch({:workspace, workspace_id}, fn ->
        Workspaces.get_workspace!(workspace_id)
      end)

  # Shouldn't exist: gone (deleted, not erased, like any delete).
  defp operations(id, %Block{alive: true}, nil),
    do: [{:update, update_operation(id, %{"alive" => false})}]

  defp operations(_id, _block, nil), do: []

  defp operations(id, nil, target) do
    {:ok, text} = TextCrdt.spans_update(nil, target["text_spans"])

    args =
      target
      |> Map.take(@fields)
      |> Map.merge(%{"id" => id, "textState" => Base.encode64(text)})

    [{:set, id, %{"command" => "set", "pointer" => pointer(id), "path" => [], "args" => args}}]
  end

  defp operations(id, %Block{} = block, target) do
    current = Activities.content(block)
    fields = for key <- @fields, current[key] != target[key], into: %{}, do: {key, target[key]}

    # A type change resets properties unless they're given.
    fields =
      if Map.has_key?(fields, "type"),
        do: Map.put(fields, "properties", target["properties"]),
        else: fields

    {detach, reparent, fields} =
      case Map.fetch(fields, "parent_id") do
        {:ok, nil} ->
          {[{:detach, update_operation(id, %{"parent_id" => nil})}], [],
           Map.delete(fields, "parent_id")}

        {:ok, parent_id} when is_binary(parent_id) ->
          {[],
           [
             {:reparent, id,
              %{
                "command" => "setParent",
                "pointer" => pointer(id),
                "path" => [],
                "args" => %{"parentId" => parent_id}
              }}
           ], Map.delete(fields, "parent_id")}

        _ ->
          {[], [], fields}
      end

    update = if fields == %{}, do: [], else: [{:update, update_operation(id, fields)}]

    detach ++
      reparent ++ update ++ text_operation(id, current["text_spans"], target["text_spans"])
  end

  # Drop stale child IDs (e.g. subpages moved elsewhere or permanently purged from trash since
  # a history snapshot) that won't belong to `parent_id` after the write, while preserving the
  # original page/container's subpages listed inside branch copies.
  defp sanitize_target_children(workspace_id, targets, blocks, ancestor_parents) do
    child_ids =
      for {_id, %{"children" => children}} <- targets,
          is_list(children),
          cid <- children,
          is_binary(cid) and match?({:ok, _}, Ecto.UUID.cast(cid)),
          uniq: true,
          do: cid

    if child_ids == [] do
      targets
    else
      missing_child_ids = Enum.reject(child_ids, &Map.has_key?(blocks, &1))

      existing_child_parents =
        if missing_child_ids == [] do
          %{}
        else
          from(b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^missing_child_ids,
            select: {b.id, b.parent_id}
          )
          |> Repo.all()
          |> Map.new()
        end

      # Find branch mappings for any target block that lives inside a branch copy.
      candidate_branch_page_ids =
        targets
        |> Map.keys()
        |> Enum.flat_map(&ancestor_chain_ids(&1, targets, blocks, ancestor_parents))
        |> Enum.uniq()

      branches_by_page =
        if candidate_branch_page_ids == [] do
          %{}
        else
          from(br in Backend.Branches.Branch,
            where:
              br.workspace_id == ^workspace_id and
                br.branch_page_id in ^candidate_branch_page_ids,
            select: {br.branch_page_id, br.page_id, br.block_ids}
          )
          |> Repo.all()
          |> Map.new(fn {branch_page_id, source_page_id, block_ids} ->
            reverse_map =
              for {orig_id, copy_id} <- block_ids || %{}, into: %{}, do: {copy_id, orig_id}

            {branch_page_id, {source_page_id, reverse_map}}
          end)
        end

      Map.new(targets, fn
        {id, %{"children" => children} = target} when is_list(children) ->
          allowed_parents =
            allowed_parents_for_target(id, targets, blocks, ancestor_parents, branches_by_page)

          filtered =
            Enum.filter(children, fn cid ->
              case expected_child_parent(cid, targets, blocks, existing_child_parents) do
                {:ok, parent_id} -> parent_id in allowed_parents
                :missing -> false
              end
            end)

          {id, Map.put(target, "children", filtered)}

        other ->
          other
      end)
    end
  end

  defp expected_child_parent(cid, targets, blocks, existing_child_parents) do
    case Map.fetch(targets, cid) do
      {:ok, nil} ->
        case blocks[cid] do
          %Block{parent_id: parent_id} -> {:ok, parent_id}
          nil -> :missing
        end

      {:ok, %{"parent_id" => parent_id}} ->
        {:ok, parent_id}

      :error ->
        case blocks[cid] do
          %Block{parent_id: parent_id} ->
            {:ok, parent_id}

          nil ->
            case Map.fetch(existing_child_parents, cid) do
              {:ok, parent_id} -> {:ok, parent_id}
              :error -> :missing
            end
        end
    end
  end

  defp allowed_parents_for_target(id, targets, blocks, ancestor_parents, branches_by_page) do
    chain = ancestor_chain_ids(id, targets, blocks, ancestor_parents)

    orig_id =
      Enum.find_value(chain, fn anc_id ->
        case Map.get(branches_by_page, anc_id) do
          {source_page_id, _reverse_map} when id == anc_id -> source_page_id
          {_source_page_id, reverse_map} -> Map.get(reverse_map, id)
          nil -> nil
        end
      end)

    if is_binary(orig_id), do: [id, orig_id], else: [id]
  end

  defp ancestor_chain_ids(id, targets, blocks, ancestor_parents),
    do: do_ancestor_chain_ids(id, targets, blocks, ancestor_parents, MapSet.new(), 0, [])

  defp do_ancestor_chain_ids(nil, _targets, _blocks, _ancestor_parents, _seen, _depth, acc),
    do: Enum.reverse(acc)

  defp do_ancestor_chain_ids(_id, _targets, _blocks, _ancestor_parents, _seen, 64, acc),
    do: Enum.reverse(acc)

  defp do_ancestor_chain_ids(id, targets, blocks, ancestor_parents, seen, depth, acc) do
    if MapSet.member?(seen, id) do
      Enum.reverse(acc)
    else
      parent_id = target_parent_id(id, targets, blocks, ancestor_parents)

      do_ancestor_chain_ids(
        parent_id,
        targets,
        blocks,
        ancestor_parents,
        MapSet.put(seen, id),
        depth + 1,
        [id | acc]
      )
    end
  end

  defp load_ancestor_parents(workspace_id, targets, blocks) do
    seed_ids =
      (for({_id, %{"parent_id" => pid}} <- targets, is_binary(pid), do: pid) ++
         for({_id, %Block{parent_id: pid}} <- blocks, is_binary(pid), do: pid))
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(blocks, &1))

    if seed_ids == [] do
      %{}
    else
      ws_bin = Ecto.UUID.dump!(workspace_id)
      seed_bins = Enum.map(seed_ids, &Ecto.UUID.dump!/1)

      sql = """
      WITH RECURSIVE anc(id, parent_id, depth) AS (
        SELECT id, parent_id, 0
        FROM blocks
        WHERE workspace_id = $1 AND id = ANY($2::uuid[])
        UNION
        SELECT b.id, b.parent_id, a.depth + 1
        FROM blocks b
        JOIN anc a ON b.id = a.parent_id
        WHERE b.workspace_id = $1 AND a.depth < 64
      )
      SELECT DISTINCT id, parent_id FROM anc
      """

      Repo.query!(sql, [ws_bin, seed_bins]).rows
      |> Map.new(fn [id, parent_id] ->
        {Ecto.UUID.load!(id), parent_id && Ecto.UUID.load!(parent_id)}
      end)
    end
  end

  defp target_parent_id(id, targets, blocks, ancestor_parents) do
    case Map.fetch(targets, id) do
      {:ok, nil} ->
        nil

      {:ok, target} ->
        target["parent_id"]

      :error ->
        case blocks[id] do
          %Block{parent_id: parent_id} -> parent_id
          nil -> Map.get(ancestor_parents, id)
        end
    end
  end

  defp target_depth(id, targets, blocks, ancestor_parents),
    do: target_depth(id, targets, blocks, ancestor_parents, MapSet.new(), 0)

  defp target_depth(nil, _targets, _blocks, _ancestor_parents, _seen, depth), do: depth
  defp target_depth(_id, _targets, _blocks, _ancestor_parents, _seen, 64), do: 64

  defp target_depth(id, targets, blocks, ancestor_parents, seen, depth) do
    if MapSet.member?(seen, id) do
      depth
    else
      case target_parent_id(id, targets, blocks, ancestor_parents) do
        nil ->
          depth

        parent_id ->
          target_depth(
            parent_id,
            targets,
            blocks,
            ancestor_parents,
            MapSet.put(seen, id),
            depth + 1
          )
      end
    end
  end

  defp text_operation(_id, same, same), do: []

  defp text_operation(id, _current, spans) do
    state = with %{text_state: state} <- Blocks.stored_text(id), do: state
    {:ok, update} = TextCrdt.spans_update(state, spans)

    [
      {:text,
       %{
         "command" => "textUpdate",
         "pointer" => pointer(id),
         "path" => [],
         "args" => %{"update" => Base.encode64(update)}
       }}
    ]
  end

  defp update_operation(id, args),
    do: %{"command" => "update", "pointer" => pointer(id), "path" => [], "args" => args}

  defp pointer(id), do: %{"table" => "block", "id" => id}
end
