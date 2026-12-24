defmodule Backend.PageSync do
  @moduledoc """
  Which pages changed, for keeping a client's copy of a workspace current.

  Every transaction that changes a block stamps the block's page with the workspace's next page
  sequence when it commits (`page_versions`, see the `add_page_versions` migration), so sequences
  become visible in commit order. A client that has seen up to a sequence learns what changed
  after it from `changed_since/3`.

  Clients keep every page's own row (title, place, icon, permissions: the workspace's
  structure) and load a page's content when they need it. `changes/4` answers the rows of
  changed pages with their versions; for content that's the hint to reload. Table rows and
  branch copies aren't part of the structure: they come only for pages the client keeps.

  A client that was away catches up with `catch_up/4` (over the workspace channel or HTTP), in
  pages, from the cursor it has. Who can see what changing stamps the pages it concerns and
  notes who lost them (`changing_access/3`). Without a cursor, or when what the user can see changed throughout
  since (`reset!/1`), the client gets the whole structure again. `load/3` answers a page's content.
  """

  import Ecto.Query

  alias Backend.{Authz, Blocks, Repo, Workspaces}
  alias Backend.Authz.Classes
  alias Backend.Permissions.Capabilities
  alias Backend.Blocks.Block

  # Tables and their views are pages too (table rows are synced through `Backend.TableSync`).
  @page_types [:page, :table, :table_view, :conversation, :agent, :app]
  @default_limit 500
  @speculative_key {__MODULE__, :speculative}
  @max_limit 2_000

  @doc "The latest page sequence of the workspace."
  def latest(workspace_id) do
    Repo.one(
      from s in "workspace_page_sequences",
        where: s.workspace_id == type(^workspace_id, Ecto.UUID),
        select: s.last_sequence
    ) || 0
  end

  @doc """
  Runs `fun`, which changes who can see `scopes`, in the current transaction: their pages are
  stamped as changed, so clients catch up on them, and each user who could see one of them
  before and can't after gets it in `removed` (`changes/4`). A scope is `{:resource, id}`, the
  block and the pages below that inherit its access, or `{:space, id}`, all pages of the Space.
  `user_ids` are the users who can lose access, `:all` when that can be anyone, `:none` when
  `fun` only gives access (grants only add up).
  """
  def changing_access(workspace_id, scopes, fun, user_ids \\ :all) do
    if Process.get(@speculative_key),
      do: fun.(),
      else: note_access(workspace_id, scopes, fun, user_ids)
  end

  @doc """
  Runs `fun` without noting who it gives or takes access (`changing_access/4`): for writes rolled
  back once they've been read (`Backend.Operations.apply_speculatively!/3`), which no client
  sees.
  """
  def speculatively(fun) do
    previous = Process.put(@speculative_key, true)

    try do
      fun.()
    after
      if previous,
        do: Process.put(@speculative_key, previous),
        else: Process.delete(@speculative_key)
    end
  end

  defp note_access(_workspace_id, [], fun, _user_ids), do: fun.()

  defp note_access(workspace_id, scopes, fun, user_ids) do
    # Only who loses access is worked out from what others may change at the same time.
    if user_ids != :none, do: lock_access!(workspace_id)

    case scope_page_ids(workspace_id, Enum.uniq(scopes)) do
      [] ->
        fun.()

      page_ids ->
        users = if user_ids == :none, do: [], else: active_users(workspace_id, user_ids)
        max_pairs = Application.get_env(:backend, :page_access_loss_max_pairs, 50_000)

        if user_ids != :none and length(page_ids) * length(users) > max_pairs do
          result = fun.()
          log_row_access!(workspace_id, page_ids)
          reset_users_sequence!(workspace_id, Enum.map(users, & &1.id))
          result
        else
          before = access(workspace_id, page_ids, users)
          result = fun.()
          now = access(workspace_id, page_ids, users)
          {changed, losses} = differences(page_ids, users, before, now)
          prune_losses!(workspace_id)
          workspace = Ecto.UUID.dump!(workspace_id)

          # Who gains a row isn't checked, so every row given access to may have new viewers.
          log_row_access!(workspace_id, if(user_ids == :none, do: page_ids, else: changed))

          Repo.query!("SELECT note_page_change(page, $2) FROM unnest($1::uuid[]) AS page", [
            Enum.map(page_ids, &Ecto.UUID.dump!/1),
            workspace
          ])

          losses =
            for {page_id, user_id} <- losses,
                do: {Ecto.UUID.dump!(page_id), Ecto.UUID.dump!(user_id)}

          if losses != [] do
            Repo.query!(
              """
              SELECT note_access_loss(page, lost_by, $3)
              FROM unnest($1::uuid[], $2::uuid[]) AS loss(page, lost_by)
              """,
              [Enum.map(losses, &elem(&1, 0)), Enum.map(losses, &elem(&1, 1)), workspace]
            )
          end

          result
        end
    end
  end

  # One access change of the workspace at a time, until the commit, from before it reads who
  # sees what: two changes that each take one of a user's last two grants would otherwise
  # both still see the other grant, and neither would note the loss. Writes that don't change
  # access, or only give it, don't wait for it.
  defp lock_access!(workspace_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended('page_access:' || $1::text, 0))", [
      workspace_id
    ])
  end

  defp active_users(_workspace_id, []), do: []

  defp active_users(workspace_id, user_ids) do
    query =
      from u in Backend.Accounts.WorkspaceUser,
        where: u.workspace_id == ^workspace_id and u.status == "active"

    query = if user_ids == :all, do: query, else: where(query, [u], u.id in ^user_ids)
    Repo.all(query)
  end

  # Table rows whose viewers changed go into the table change log, so devices keeping the
  # table get or drop them (`Backend.TableSync`). A row's own block changes are logged by
  # triggers; who can see it isn't part of its block.
  defp log_row_access!(_workspace_id, []), do: :ok

  defp log_row_access!(workspace_id, page_ids) do
    Repo.all(
      from b in Block,
        where:
          b.workspace_id == ^workspace_id and b.id in ^page_ids and
            b.table_row and not is_nil(b.parent_id),
        select: {b.parent_id, b.id}
    )
    |> Enum.group_by(&elem(&1, 0), &Ecto.UUID.dump!(elem(&1, 1)))
    |> Enum.each(fn {table_id, row_ids} ->
      Repo.query!(
        "INSERT INTO table_changes (table_id, kind, row_ids) VALUES ($1, 'meta', $2)",
        [Ecto.UUID.dump!(table_id), row_ids]
      )
    end)
  end

  @prune_batch 500

  # Losses older than the retention go, a bounded number per access change; cursors from before
  # the latest pruned load everything again (`reset_after?/2`).
  defp prune_losses!(workspace_id) do
    days = Application.get_env(:backend, :page_access_loss_retention_days, 30)

    Repo.query!(
      """
      WITH old AS (
        SELECT ctid FROM page_access_losses
        WHERE workspace_id = $1 AND inserted_at < now() - make_interval(days => $2)
        LIMIT $3
      ), pruned AS (
        DELETE FROM page_access_losses WHERE ctid IN (SELECT ctid FROM old) RETURNING sequence
      )
      UPDATE workspace_page_sequences
      SET losses_pruned_through = GREATEST(losses_pruned_through, (SELECT max(sequence) FROM pruned))
      WHERE workspace_id = $1 AND EXISTS (SELECT 1 FROM pruned)
      """,
      [Ecto.UUID.dump!(workspace_id), days, @prune_batch]
    )
  end

  # One statement per kind of scope, however many.
  defp scope_page_ids(workspace_id, scopes) do
    workspace = Ecto.UUID.dump!(workspace_id)

    scopes
    |> Enum.group_by(&elem(&1, 0), &Ecto.UUID.dump!(elem(&1, 1)))
    |> Enum.flat_map(fn {kind, ids} ->
      function =
        case kind do
          :resource -> "page_tree_ids"
          :space -> "space_page_ids"
        end

      Repo.query!("SELECT #{function}(id, $2) FROM unnest($1::uuid[]) AS id", [ids, workspace]).rows
    end)
    |> Enum.map(fn [id] -> Ecto.UUID.load!(id) end)
    |> Enum.uniq()
  end

  # `users`' capabilities on the pages now, evaluated per grant key (`Backend.Authz.Classes`).
  defp access(_workspace_id, _page_ids, []), do: nil

  defp access(workspace_id, page_ids, users) do
    pages =
      Repo.all(from b in Block, where: b.workspace_id == ^workspace_id and b.id in ^page_ids)

    resources = Authz.block_resources(pages)
    index = Authz.binding_index(workspace_id)

    try do
      principals = Authz.user_principals(Enum.map(users, & &1.id), workspace_id)
      context = Classes.context(principals)
      described = Enum.map(pages, &Classes.describe(&1, resources, index))

      %{
        principals: principals,
        by_type: context.by_type,
        answers: Classes.evaluate(described, context, resources)
      }
    after
      Authz.drop_index(index)
    end
  end

  # `{pages whose viewers changed, [{page_id, user_id}] who lost one}`. Users the page isn't
  # shared with see what their account type does, so they are compared once per account type;
  # the others one by one.
  defp differences(_page_ids, [], _before, _now), do: {[], []}

  defp differences(page_ids, users, before, now) do
    type = fn state, user_id ->
      case state.principals[user_id] do
        %{member: %{account_type: type}} -> type
        _ -> nil
      end
    end

    sees = fn state, page_id, user_id ->
      case Map.fetch(state.answers, page_id) do
        {:ok, answers} ->
          Capabilities.includes?(Classes.mask(answers, type.(state, user_id), user_id), :view)

        :error ->
          false
      end
    end

    # Whose account type changed are compared alone too.
    moved =
      for %{id: id} <- users, type.(before, id) != type.(now, id), into: MapSet.new(), do: id

    compared =
      for page_id <- page_ids do
        own =
          for state <- [before, now],
              answers = Map.get(state.answers, page_id),
              answers != nil,
              user_id <- Map.keys(answers.own),
              into: moved,
              do: user_id

        alone =
          Enum.flat_map(own, fn user_id ->
            seen = sees.(before, page_id, user_id)
            if seen != sees.(now, page_id, user_id), do: [{user_id, seen}], else: []
          end)

        by_type =
          Enum.flat_map(before.by_type, fn {account_type, user_ids} ->
            seen = default_sees?(before, page_id, account_type)

            if seen != default_sees?(now, page_id, account_type),
              do: for(user_id <- user_ids, not MapSet.member?(own, user_id), do: {user_id, seen}),
              else: []
          end)

        {page_id, alone ++ by_type}
      end

    changed = for {page_id, [_ | _]} <- compared, do: page_id
    losses = for {page_id, users} <- compared, {user_id, true} <- users, do: {page_id, user_id}
    {changed, losses}
  end

  defp default_sees?(state, page_id, account_type) do
    case Map.fetch(state.answers, page_id) do
      {:ok, answers} -> Capabilities.includes?(Map.get(answers.default, account_type, 0), :view)
      :error -> false
    end
  end

  @kept_access_changes 1_000

  @doc """
  Who has which grants changed, in the current transaction: whoever holds users' grants to
  check changed pages with (`Backend.WorkspaceDelivery.Audience`) reads them again, before the
  pages this transaction stamps (`changed_since_with_access/3`). `user_ids` are the users whose
  groups or account type changed, `binding_ids` the bindings added, changed or deleted
  (`:all`: any). Run it late in the transaction: it holds the workspace's sequence row until
  the commit, as the commit does.
  """
  def note_access_change!(workspace_id, user_ids \\ [], binding_ids \\ :all) do
    true = Repo.in_transaction?()
    workspace = Ecto.UUID.dump!(workspace_id)

    dump = fn ids ->
      if ids == :all, do: nil, else: Enum.map(Enum.uniq(ids), &Ecto.UUID.dump!/1)
    end

    Repo.query!(
      """
      WITH next AS (
        INSERT INTO workspace_page_sequences AS s (workspace_id, access_changes) VALUES ($1, 1)
        ON CONFLICT (workspace_id) DO UPDATE SET access_changes = s.access_changes + 1
        RETURNING access_changes
      ), noted AS (
        INSERT INTO workspace_access_changes (workspace_id, number, user_ids, binding_ids)
        SELECT $1, access_changes, $2, $3 FROM next
      )
      DELETE FROM workspace_access_changes
      WHERE workspace_id = $1 AND number <= (SELECT access_changes FROM next) - $4
      """,
      [workspace, dump.(user_ids), dump.(binding_ids), @kept_access_changes]
    )

    :ok
  end

  @doc """
  The workspace's count of grant changes, and what changed after `after_count` (`nil`: nothing
  is known yet): `:none`, or `%{users:, bindings:}`, the ids of the users whose groups or account
  type changed and of the bindings changed (`note_access_change!/3`), `:all` for any. Read after
  the count, so every change counted is there, unless pruned: then it's all of them.
  """
  def access_changes_since(workspace_id, after_count) do
    [[count, first, all_users, all_bindings, users, bindings]] =
      Repo.query!(
        """
        SELECT coalesce((SELECT access_changes FROM workspace_page_sequences WHERE workspace_id = $1), 0),
               min(number), bool_or(user_ids IS NULL), bool_or(binding_ids IS NULL),
               (SELECT array_agg(DISTINCT id) FROM workspace_access_changes c, unnest(c.user_ids) AS id
                WHERE c.workspace_id = $1 AND c.number > $2),
               (SELECT array_agg(DISTINCT id) FROM workspace_access_changes c, unnest(c.binding_ids) AS id
                WHERE c.workspace_id = $1 AND c.number > $2)
        FROM workspace_access_changes WHERE workspace_id = $1 AND number > $2
        """,
        [Ecto.UUID.dump!(workspace_id), after_count || -1]
      ).rows

    load = fn
      true, _ids -> :all
      _all, ids -> Enum.map(ids || [], &Ecto.UUID.load!/1)
    end

    changes =
      cond do
        after_count == nil -> %{users: :all, bindings: :all}
        count == after_count -> :none
        first != after_count + 1 -> %{users: :all, bindings: :all}
        true -> %{users: load.(all_users, users), bindings: load.(all_bindings, bindings)}
      end

    {count, changes}
  end

  @doc """
  What `user` can see changed throughout (their account type): their cursors from before get
  the whole structure again. Takes the sequence when called, not at commit; these changes are
  rare.
  """
  def reset!(user) do
    reset_users!(user.workspace_id, [user.id], [])
  end

  @doc """
  Marks `user_ids` (or `:all` active users in the workspace) for a full structure reset on their
  next catch-up and records the access change for live delivery. Used when group memberships
  change via SCIM/OIDC or when a large space/role revocation exceeds the per-page loss threshold.
  """
  def reset_users!(workspace_id, user_ids, binding_ids \\ :all)

  def reset_users!(_workspace_id, [], _binding_ids), do: :ok

  def reset_users!(workspace_id, user_ids, binding_ids) do
    reset_users_sequence!(workspace_id, user_ids)
    note_access_change!(workspace_id, user_ids, binding_ids)
  end

  defp reset_users_sequence!(_workspace_id, []), do: :ok

  defp reset_users_sequence!(workspace_id, :all) do
    Repo.query!(
      """
      WITH next AS (
        INSERT INTO workspace_page_sequences AS s (workspace_id, last_sequence) VALUES ($1, 1)
        ON CONFLICT (workspace_id) DO UPDATE
        SET last_sequence = s.last_sequence + 1
        RETURNING last_sequence
      )
      UPDATE workspace_users SET page_reset_sequence = (SELECT last_sequence FROM next)
      WHERE workspace_id = $1 AND status = 'active'
      """,
      [Ecto.UUID.dump!(workspace_id)]
    )

    Backend.Events.after_commit(fn ->
      Backend.WorkspaceDelivery.notify_pages_stale(workspace_id, :all)
    end)

    :ok
  end

  defp reset_users_sequence!(workspace_id, user_ids) when is_list(user_ids) do
    unique_ids = Enum.uniq(user_ids)

    Repo.query!(
      """
      WITH next AS (
        INSERT INTO workspace_page_sequences AS s (workspace_id, last_sequence) VALUES ($1, 1)
        ON CONFLICT (workspace_id) DO UPDATE
        SET last_sequence = s.last_sequence + 1
        RETURNING last_sequence
      )
      UPDATE workspace_users SET page_reset_sequence = (SELECT last_sequence FROM next)
      WHERE workspace_id = $1 AND id = ANY($2::uuid[])
      """,
      [Ecto.UUID.dump!(workspace_id), Enum.map(unique_ids, &Ecto.UUID.dump!/1)]
    )

    Backend.Events.after_commit(fn ->
      Backend.WorkspaceDelivery.notify_pages_stale(workspace_id, unique_ids)
    end)

    :ok
  end

  @doc """
  The next part of what `user` is missing after `cursor` (`nil`: everything), up to `limit`
  pages: `%{cursor:, hasMore:, reset:, pages:, removed:}`, pages as in `changes/4`. The client
  continues with `cursor` while `hasMore`. With `reset`, the client drops the pages this catch-up
  (all its parts) doesn't send. `kept` are the pages the client keeps besides the structure.
  """
  def catch_up(user, cursor, kept \\ MapSet.new(), opts \\ []) do
    limit = opts |> Keyword.get(:limit, @default_limit) |> min(@max_limit) |> max(1)
    workspace_id = user.workspace_id

    with {:ok, cursor} <- parse_cursor(cursor) do
      case cursor do
        {:changes, position} ->
          if reset_after?(user, position),
            do: {:ok, everything(user, latest(workspace_id), nil, kept, limit)},
            else: {:ok, changes_after(user, position, kept, limit)}

        {:everything, start, after_id} ->
          {:ok, everything(user, start, after_id, kept, limit)}

        nil ->
          {:ok, everything(user, latest(workspace_id), nil, kept, limit)}
      end
    end
  end

  defp changes_after(user, position, kept, limit) do
    # Every sequence up to it has committed, its changes with it.
    latest = latest(user.workspace_id)
    versions = changed_since(user.workspace_id, position, limit)
    more? = length(versions) == limit

    through =
      case List.last(versions) do
        {_page_id, sequence} when more? -> sequence
        {_page_id, sequence} -> max(sequence, latest)
        nil -> max(position_sequence(position), latest)
      end

    cursor =
      case List.last(versions) do
        {page_id, sequence} when more? -> "#{sequence}:#{page_id}"
        _ -> Integer.to_string(through)
      end

    user
    |> changes(Map.new(versions), kept, {position_sequence(position), through})
    |> Map.merge(%{cursor: cursor, hasMore: more?, reset: false})
  end

  # The whole structure, page ids in order, as it is when each part is read; changes from `start`
  # on come with the next catch-up.
  defp everything(user, start, after_id, kept, limit) do
    workspace_id = user.workspace_id
    branch_pages = Backend.Branches.branch_page_ids(workspace_id)
    kept = MapSet.to_list(kept)

    query =
      from block in Block,
        where: block.workspace_id == ^workspace_id and block.type in ^@page_types,
        where:
          (not block.table_row and
             block.id not in subquery(branch_pages)) or block.id in ^kept,
        order_by: block.id,
        limit: ^limit

    query = if after_id, do: where(query, [block], block.id > ^after_id), else: query
    blocks = Repo.all(query)
    more? = length(blocks) == limit
    visible = Authz.with_cache(fn -> visible_with_access(blocks, user) end)
    versions = versions(Enum.map(visible, fn {block, _access} -> block.id end))

    %{
      cursor:
        if(more?,
          do: "all:#{start}:#{List.last(blocks).id}",
          else: Integer.to_string(start)
        ),
      hasMore: more?,
      reset: true,
      pages:
        Enum.map(visible, fn {block, access} ->
          serialize_page(block, Map.get(versions, block.id, 0), access)
        end),
      removed: []
    }
  end

  @doc """
  A page's content for `user`: the page and its blocks down to, not into, child pages, with text
  states, its version, and the user's access. The version is read first, so the content is at
  least that new. With `since`, the version of the content the client has, only the blocks
  changed after it, and as `removed` those deleted since.
  """
  def load(user, page_id, since \\ nil) do
    with {:ok, page_id} <- Ecto.UUID.cast(page_id),
         %Block{} = page <-
           Repo.get_by(Block, id: page_id, workspace_id: user.workspace_id) ||
             Backend.Tables.ensure_row_page!(user.workspace_id, page_id, user),
         true <- Authz.can?(user, :view, page) do
      version = Map.get(versions([page.id]), page.id, 0)

      {blocks, removed} =
        if since, do: changed_content(page, since), else: {[page | content(page)], []}

      blocks = Authz.filter_viewable_blocks(blocks, user)
      text_states = blocks |> Enum.map(& &1.id) |> Blocks.text_states()
      workspace = Workspaces.get_workspace!(page.workspace_id)

      body = %{
        pageId: page.id,
        version: version,
        blocks:
          Enum.map(blocks, fn block ->
            case Map.fetch(text_states, block.id) do
              {:ok, state} ->
                block |> Blocks.serialize() |> Map.put(:textState, Base.encode64(state))

              :error ->
                Blocks.serialize(block)
            end
          end),
        access:
          Authz.access_snapshot(user, workspace,
            resources:
              [page | blocks]
              |> Enum.filter(
                &(&1.type in [:page, :table, :table_view, :conversation, :agent, :app])
              )
              |> Enum.uniq_by(& &1.id)
          )
      }

      {:ok, if(since, do: Map.merge(body, %{since: since, removed: removed}), else: body)}
    else
      _ -> {:error, :not_found}
    end
  end

  # The page's blocks changed after `since` (`block_versions`), and the ids of those deleted.
  defp changed_content(page, since) do
    ids =
      Repo.all(
        from v in "block_versions",
          where: v.page_id == type(^page.id, Ecto.UUID) and v.sequence > ^since,
          select: type(v.block_id, Ecto.UUID)
      )

    blocks =
      Repo.all(from b in Block, where: b.workspace_id == ^page.workspace_id and b.id in ^ids)

    found = MapSet.new(blocks, & &1.id)
    {blocks, Enum.reject(ids, &MapSet.member?(found, &1))}
  end

  # The blocks below `page` down to, not into, child pages, branch copies and table rows left out
  # (devices keep tables through `Backend.TableSync`). Blocks listed
  # in their children that live elsewhere (a branch page lists the original's child pages) come
  # as they are.
  defp content(page) do
    ids =
      Repo.query!(
        """
        WITH RECURSIVE content(id, type) AS (
          SELECT id, type::text FROM blocks WHERE workspace_id = $1 AND parent_id = $2 AND NOT table_row
          UNION ALL
          SELECT b.id, b.type::text FROM blocks b JOIN content c ON b.parent_id = c.id
          WHERE b.workspace_id = $1 AND c.type NOT IN ('page', 'table', 'conversation', 'agent', 'app')
            AND NOT b.table_row
        )
        SELECT id FROM content
        """,
        [Ecto.UUID.dump!(page.workspace_id), Ecto.UUID.dump!(page.id)]
      ).rows
      |> Enum.map(fn [id] -> Ecto.UUID.load!(id) end)

    branch_pages = Backend.Branches.branch_page_ids(page.workspace_id)

    blocks =
      Repo.all(
        from b in Block,
          where: b.workspace_id == ^page.workspace_id and b.id in ^ids,
          where: b.id not in subquery(branch_pages)
      )

    known = MapSet.new([page.id | Enum.map(blocks, & &1.id)])

    elsewhere =
      [page | Enum.reject(blocks, &(&1.type in @page_types))]
      |> Enum.flat_map(& &1.children)
      |> Enum.reject(&MapSet.member?(known, &1))
      |> Enum.uniq()

    if elsewhere == [],
      do: blocks,
      else:
        blocks ++
          Repo.all(
            from b in Block, where: b.workspace_id == ^page.workspace_id and b.id in ^elsewhere
          )
  end

  def parse_cursor(nil), do: {:ok, nil}
  def parse_cursor(""), do: {:ok, nil}

  def parse_cursor(cursor) when is_binary(cursor) do
    case String.split(cursor, ":") do
      [sequence] ->
        with {:ok, sequence} <- parse_sequence(sequence), do: {:ok, {:changes, sequence}}

      ["all", start, after_id] ->
        with {:ok, start} <- parse_sequence(start),
             {:ok, after_id} <- Ecto.UUID.cast(after_id),
             do: {:ok, {:everything, start, after_id}}

      [sequence, page_id] ->
        with {:ok, sequence} <- parse_sequence(sequence),
             {:ok, page_id} <- Ecto.UUID.cast(page_id),
             do: {:ok, {:changes, {sequence, page_id}}}

      _invalid ->
        {:error, :invalid_cursor}
    end
    |> case do
      {:ok, _cursor} = ok -> ok
      _invalid -> {:error, :invalid_cursor}
    end
  end

  def parse_cursor(_cursor), do: {:error, :invalid_cursor}

  defp parse_sequence(text) do
    case Integer.parse(text) do
      {sequence, ""} when sequence >= 0 -> {:ok, sequence}
      _invalid -> :error
    end
  end

  defp position_sequence({sequence, _page_id}), do: sequence
  defp position_sequence(sequence), do: sequence

  # What the user can see changed throughout, or losses after the position were pruned.
  defp reset_after?(user, position) do
    sequence = position_sequence(position)

    Repo.exists?(
      from u in "workspace_users",
        where: u.id == type(^user.id, Ecto.UUID) and u.page_reset_sequence > ^sequence
    ) or
      Repo.exists?(
        from s in "workspace_page_sequences",
          where:
            s.workspace_id == type(^user.workspace_id, Ecto.UUID) and
              s.losses_pruned_through > ^sequence
      )
  end

  defp versions(page_ids) do
    Repo.all(
      from v in "page_versions",
        where: v.page_id in type(^page_ids, {:array, Ecto.UUID}),
        select: {type(v.page_id, Ecto.UUID), v.sequence}
    )
    |> Map.new()
  end

  @doc """
  Pages changed after `position`, oldest first: `[{page_id, sequence}]`. A position is a
  sequence, or `{sequence, page_id}` to continue inside one (a transaction can change many pages).
  """
  def changed_since(workspace_id, position, limit \\ 1_000)

  def changed_since(workspace_id, sequence, limit) when is_integer(sequence),
    do: changed_since(workspace_id, dynamic([v], v.sequence > ^sequence), limit)

  def changed_since(workspace_id, {sequence, page_id}, limit),
    do:
      changed_since(
        workspace_id,
        dynamic(
          [v],
          v.sequence > ^sequence or
            (v.sequence == ^sequence and v.page_id > type(^page_id, Ecto.UUID))
        ),
        limit
      )

  def changed_since(workspace_id, %Ecto.Query.DynamicExpr{} = after_position, limit) do
    Repo.all(
      from v in "page_versions",
        where: v.workspace_id == type(^workspace_id, Ecto.UUID),
        where: ^after_position,
        order_by: [asc: v.sequence, asc: v.page_id],
        limit: ^limit,
        select: {type(v.page_id, Ecto.UUID), v.sequence}
    )
  end

  @doc """
  `changed_since/3` with the workspace's count of grant changes (`note_access_change!/1`), read
  together: a grant change whose pages are among them is counted.
  """
  def changed_since_with_access(workspace_id, position, limit \\ 1_000) do
    {sequence, page_id} =
      case position do
        {sequence, page_id} -> {sequence, Ecto.UUID.dump!(page_id)}
        sequence -> {sequence, nil}
      end

    rows =
      Repo.query!(
        """
        SELECT s.access_changes, v.page_id, v.sequence
        FROM workspace_page_sequences s
        LEFT JOIN LATERAL (
          SELECT page_id, sequence FROM page_versions
          WHERE workspace_id = s.workspace_id
            AND (sequence > $2 OR ($3::uuid IS NOT NULL AND sequence = $2 AND page_id > $3))
          ORDER BY sequence, page_id
          LIMIT $4
        ) v ON true
        WHERE s.workspace_id = $1
        """,
        [Ecto.UUID.dump!(workspace_id), sequence, page_id, limit]
      ).rows

    case rows do
      [] ->
        {[], 0}

      [[access_changes | _] | _] ->
        {for([_, id, sequence] <- rows, id, do: {Ecto.UUID.load!(id), sequence}), access_changes}
    end
  end

  @doc """
  What every user's `pages.changed` needs of the changed pages `versions`
  (`%{page_id => sequence}`), read once for all of `user_ids`: `structure`, the pages of the
  workspace's structure, `others` (`%{page_id => sequence}`), table rows and branch copies, which
  come only to clients keeping them (`kept_changes/2`), `other_parents`, the blocks these are in
  (a row's table), `gone`, the deleted pages, and `lost`,
  `%{user_id => [{page_id, sequence}]}`, the pages each user lost in the sequences
  `{after, through}` (`changing_access/3`).
  """
  def shared_changes(workspace_id, versions, user_ids, {after_sequence, through}) do
    ids = Map.keys(versions)
    pages = pages(workspace_id, ids)
    found = MapSet.new(pages, & &1.block.id)
    {structure, others} = Enum.split_with(pages, & &1.structure?)

    lost =
      if user_ids == [] do
        %{}
      else
        Repo.all(
          from l in "page_access_losses",
            where:
              l.workspace_id == type(^workspace_id, Ecto.UUID) and
                l.user_id in type(^user_ids, {:array, Ecto.UUID}) and
                l.sequence > ^after_sequence and l.sequence <= ^through,
            select: {type(l.user_id, Ecto.UUID), type(l.page_id, Ecto.UUID), l.sequence}
        )
        |> Enum.group_by(&elem(&1, 0), fn {_user_id, page_id, sequence} -> {page_id, sequence} end)
      end

    %{
      structure: Enum.map(structure, & &1.block),
      others: Map.new(others, &{&1.block.id, Map.fetch!(versions, &1.block.id)}),
      other_parents: for(%{block: %{parent_id: id}} when id != nil <- others, uniq: true, do: id),
      gone: Enum.reject(ids, &MapSet.member?(found, &1)),
      lost: lost
    }
  end

  @doc "A changed page's row as `changes/4` sends it, but its `access`, which is the user's."
  def page_row(block, version), do: block |> Blocks.serialize() |> Map.put(:version, version)

  @doc """
  The rows of the changed pages `versions` (`%{page_id => sequence}`) that aren't part of the
  structure (`shared_changes/4`) and `user` can see.
  """
  def kept_changes(_user, versions) when map_size(versions) == 0, do: []

  def kept_changes(user, versions) do
    blocks =
      Repo.all(
        from b in Block,
          where: b.workspace_id == ^user.workspace_id and b.id in ^Map.keys(versions)
      )

    Authz.with_cache(fn -> visible_with_access(blocks, user) end)
    |> Enum.map(fn {block, mask} ->
      serialize_page(block, Map.fetch!(versions, block.id), mask)
    end)
  end

  @doc """
  What `user` gets of the changed pages `versions` (`%{page_id => sequence}`):
  `%{pages: [page row with version and the user's capabilities on it (access)],
  removed: [page_id]}`. Removed are the pages deleted and
  those the user lost (`changing_access/3`) in the sequences `{after, through}`. Pages the user
  can't see aren't sent at all. Table rows and branch copies come only when in `kept`, the
  pages the client keeps.
  """
  def changes(user, versions, kept, {after_sequence, through}) do
    ids = Map.keys(versions)
    pages = pages(user.workspace_id, ids)
    found = MapSet.new(pages, & &1.block.id)

    visible =
      Authz.with_cache(fn ->
        pages
        |> Enum.filter(&(&1.structure? or MapSet.member?(kept, &1.block.id)))
        |> Enum.map(& &1.block)
        |> visible_with_access(user)
      end)

    sent = MapSet.new(visible, fn {block, _access} -> block.id end)
    gone = Enum.reject(ids, &MapSet.member?(found, &1))

    # A page lost and given back since comes as it is now.
    lost =
      Repo.all(
        from l in "page_access_losses",
          where:
            l.user_id == type(^user.id, Ecto.UUID) and l.sequence > ^after_sequence and
              l.sequence <= ^through,
          distinct: true,
          select: type(l.page_id, Ecto.UUID)
      )
      |> Enum.reject(&MapSet.member?(sent, &1))

    %{
      pages:
        Enum.map(visible, fn {block, access} ->
          serialize_page(block, Map.fetch!(versions, block.id), access)
        end),
      removed: Enum.uniq(gone ++ lost)
    }
  end

  # The pages the user can see, each with the user's capabilities on it.
  defp visible_with_access(blocks, user) do
    Authz.preload_blocks(blocks)

    blocks
    |> Enum.map(&{&1, Authz.effective_capability_mask(user, &1)})
    |> Enum.filter(fn {_block, mask} -> Capabilities.includes?(mask, :view) end)
  end

  defp serialize_page(block, version, mask) do
    block
    |> Blocks.serialize()
    |> Map.merge(%{version: version, access: Authz.encode_mask(mask)})
  end

  defp pages(_workspace_id, []), do: []

  defp pages(workspace_id, ids) do
    branch_pages =
      Repo.all(
        from branch in Backend.Branches.Branch,
          where: branch.workspace_id == ^workspace_id and branch.branch_page_id in ^ids,
          select: branch.branch_page_id
      )
      |> MapSet.new()

    Repo.all(
      from block in Block,
        where: block.workspace_id == ^workspace_id and block.id in ^ids
    )
    |> Enum.map(fn block ->
      %{
        block: block,
        structure?: not block.table_row and not MapSet.member?(branch_pages, block.id)
      }
    end)
  end
end
