defmodule Backend.Activities do
  @moduledoc """
  A page's update list, and its history.

  Each commit records the blocks it changed in `page_edits`: one row per block and stretch of
  editing by one author, holding the block's content before the stretch's first change
  (`value_before`) and after its latest one (`value_after`). A change extends the block's newest
  row if it's by the same author and that row changed less than 10 minutes ago; otherwise it
  starts a new row, so an edit by someone else in between is always its own step.

  The update list groups rows when read (`list/2`): consecutive rows by one author, without a
  pause of 10 minutes or more, form an entry (`Backend.Activities.Entry`).

  Content is plain values (`content/1`), never Loro data, so history doesn't depend on text CRDT
  history. Going back from the current page through the values before later rows gives the page
  at any point (`changes_since/2`). Rows older than the workspace's history window are removed
  on commit.
  """

  import Ecto.Query

  alias Backend.Activities.{Edit, Entry}
  alias Backend.Blocks.Block
  alias Backend.Repo
  alias Backend.Workspaces.HistorySettings

  @pause_seconds 600
  @page_types [:page, :table, :conversation, :agent, :app]
  @page_type_names Enum.map(@page_types, &Atom.to_string/1)
  @rows_per_page 500
  @trim_batch 200
  @transaction_trim_batch 50

  @type content :: %{String.t() => term()}

  @doc "A block's content as history stores it; `nil` for a block that doesn't exist."
  @spec content(Block.t() | nil) :: content() | nil
  def content(nil), do: nil

  def content(%Block{} = block) do
    %{
      "type" => to_string(block.type),
      "alive" => block.alive,
      "parent_id" => block.parent_id,
      "children" => block.children,
      "properties" => block.properties,
      "text_spans" => block.text_spans
    }
  end

  @doc """
  Records a transaction's block writes (`%{block_id => {old, new}}`, blocks as structs, `old`
  `nil` for created ones) on the pages they belong to: the page containing the block before and
  after the transaction, if it moved.
  """
  def record!(workspace_id, actor_id, writes, now \\ DateTime.utc_now()) do
    changes =
      for {block_id, {old, new}} <- writes,
          {old, new} <- [{content(old), content(new)}],
          old != new,
          do: {block_id, old, new}

    pages = pages_of(workspace_id, changes)

    for {block_id, old, new} <- changes, page_id <- Map.get(pages, block_id, []) do
      record_block!(workspace_id, actor_id, page_id, block_id, old, new, now)
    end

    :ok
  end

  @doc """
  Removes a bounded number of the workspace's edits older than its history window, and of its
  transactions older than `transaction_cutoff` (`Backend.Operations`): what each commit does,
  in one statement.
  """
  def trim!(workspace_id, transaction_cutoff, now \\ DateTime.utc_now()) do
    Repo.query!(
      """
      WITH window_days AS (
        SELECT coalesce((history_settings->>'history_window_days')::int, $2) AS days
        FROM workspaces WHERE id = $1
      ),
      edits AS (
        DELETE FROM page_edits WHERE id IN (
          SELECT id FROM page_edits
          WHERE workspace_id = $1
            AND changed_at < $3::timestamp - make_interval(days => (SELECT days FROM window_days))
          ORDER BY changed_at LIMIT $4
        )
      )
      DELETE FROM transactions WHERE id IN (
        SELECT id FROM transactions
        WHERE workspace_id = $1 AND inserted_at < $5
        ORDER BY inserted_at LIMIT $6
      )
      """,
      [
        Ecto.UUID.dump!(workspace_id),
        HistorySettings.defaults().history_window_days,
        now,
        @trim_batch,
        transaction_cutoff,
        @transaction_trim_batch
      ]
    )

    :ok
  end

  @doc """
  A page's update list, newest first. `:before` pages back from an entry's `ended_at`. Returns
  the entries and whether there are older ones.
  """
  @spec list(String.t(), keyword()) :: {[Entry.t()], boolean()}
  def list(page_id, opts \\ []) do
    query =
      from e in Edit,
        where: e.page_id == ^page_id,
        order_by: [desc: e.changed_at],
        limit: @rows_per_page,
        preload: :actor

    query =
      case Keyword.get(opts, :before) do
        nil -> query
        before -> from e in query, where: e.changed_at < ^before
      end

    rows = Repo.all(query)
    more? = length(rows) == @rows_per_page

    entries =
      rows |> Enum.reverse() |> group() |> Enum.reverse() |> Enum.reject(&(&1.edits == []))

    # The oldest entry may continue beyond the rows read; it comes with the next page.
    entries = if more? and length(entries) > 1, do: Enum.drop(entries, -1), else: entries
    {entries, more?}
  end

  @doc "When the entry with this id (its newest row) on the page ended; `nil` if there is none."
  @spec entry_end(String.t(), String.t()) :: DateTime.t() | nil
  def entry_end(page_id, entry_id) do
    Repo.one(
      from e in Edit, where: e.id == ^entry_id and e.page_id == ^page_id, select: e.changed_at
    )
  end

  @doc """
  What changed in the page's blocks after `at`: for every block with a later edit, its content at
  that point (`nil` if it didn't exist yet). The page as it was then is its current blocks with
  these values in place.
  """
  @spec changes_since(String.t(), DateTime.t()) :: %{String.t() => content() | nil}
  def changes_since(page_id, %DateTime{} = at) do
    Repo.all(
      from e in Edit,
        where: e.page_id == ^page_id and e.changed_at > ^at,
        order_by: [desc: e.started_at],
        select: {e.block_id, e.value_before}
    )
    # Newest first, so each block ends up with its value before its earliest later edit.
    |> Map.new()
  end

  @doc "The plain text of rendered spans: mentions by their label, as `blocks.text` has it."
  def plain_text(spans) do
    Enum.map_join(spans || [], fn span ->
      case span["attributes"] do
        %{"mention" => %{"label" => label}} ->
          String.duplicate(label, length(String.codepoints(span["insert"])))

        _plain ->
          String.replace(span["insert"], <<0xFFFC::utf8>>, "")
      end
    end)
  end

  defp record_block!(workspace_id, actor_id, page_id, block_id, old, new, now) do
    latest =
      Repo.one(
        from e in Edit,
          where: e.page_id == ^page_id and e.block_id == ^block_id,
          order_by: [desc: e.changed_at],
          limit: 1,
          lock: "FOR UPDATE"
      )

    open? =
      latest != nil and latest.actor_id == actor_id and
        DateTime.diff(now, latest.changed_at) < @pause_seconds

    cond do
      # Changed back to how the stretch started: nothing visible is left of it.
      open? and kind(latest.value_before, new) == nil ->
        Repo.delete!(latest)

      open? ->
        latest |> Ecto.Changeset.change(value_after: new, changed_at: now) |> Repo.update!()

      kind(old, new) == nil ->
        :ok

      true ->
        Repo.insert!(%Edit{
          workspace_id: workspace_id,
          page_id: page_id,
          block_id: block_id,
          actor_id: actor_id,
          started_at: now,
          changed_at: now,
          value_before: old,
          value_after: new
        })
    end
  end

  # Rows oldest first into entries: a new one when the author changes or after a pause.
  defp group(rows) do
    rows
    |> Enum.chunk_while(
      nil,
      fn
        row, nil ->
          {:cont, {row.actor_id, row.changed_at, [row]}}

        row, {actor_id, last_change, group_rows} = group ->
          if row.actor_id == actor_id and
               DateTime.diff(row.started_at, last_change) < @pause_seconds,
             do: {:cont, {actor_id, latest(last_change, row.changed_at), [row | group_rows]}},
             else: {:cont, entry(group), {row.actor_id, row.changed_at, [row]}}
      end,
      fn
        nil -> {:cont, nil}
        group -> {:cont, entry(group), nil}
      end
    )
  end

  defp entry({_actor_id, _last_change, rows}) do
    # Rows of one transaction share their time; the id decides, so the entry's id is stable.
    rows = Enum.sort_by(rows, &{DateTime.to_unix(&1.changed_at, :microsecond), &1.id})
    newest = List.last(rows)

    # One edit per block, in the order the blocks were first changed.
    edits =
      rows
      |> Enum.group_by(& &1.block_id)
      |> Enum.map(fn {block_id, block_rows} ->
        {block_id, Enum.sort_by(block_rows, &DateTime.to_unix(&1.started_at, :microsecond))}
      end)
      |> Enum.sort_by(fn {block_id, [first | _]} ->
        {DateTime.to_unix(first.started_at, :microsecond), block_id}
      end)
      |> Enum.flat_map(fn {block_id, [first | _] = block_rows} ->
        after_value = List.last(block_rows).value_after

        case kind(first.value_before, after_value) do
          nil ->
            []

          kind ->
            [
              %{
                block_id: block_id,
                kind: kind,
                value_before: first.value_before,
                value_after: after_value
              }
            ]
        end
      end)

    %Entry{
      id: newest.id,
      actor: newest.actor,
      started_at: rows |> Enum.map(& &1.started_at) |> Enum.min(DateTime),
      ended_at: newest.changed_at,
      edits: edits
    }
  end

  defp latest(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  # Nothing visible happened (unchanged, or created and deleted again): no edit.
  defp kind(same, same), do: nil
  defp kind(nil, %{"alive" => false}), do: nil
  defp kind(nil, _new), do: "created"
  defp kind(%{"alive" => true}, %{"alive" => false}), do: "deleted"
  defp kind(_old, _new), do: "changed"

  # The pages each changed block belongs to: itself if it is a page, otherwise the nearest page
  # above its parent before and after the change.
  defp pages_of(workspace_id, changes) do
    starts =
      Map.new(changes, fn {block_id, old, new} ->
        starts =
          [old, new]
          |> Enum.reject(&is_nil/1)
          |> Enum.flat_map(fn content ->
            cond do
              content["type"] in @page_type_names -> [{:page, block_id}]
              content["parent_id"] -> [{:block, content["parent_id"]}]
              true -> []
            end
          end)
          |> Enum.uniq()

        {block_id, starts}
      end)

    parents = for {:block, id} <- starts |> Map.values() |> Enum.concat(), do: id
    nearest = nearest_pages(workspace_id, parents)

    Map.new(starts, fn {block_id, starts} ->
      pages =
        starts
        |> Enum.flat_map(fn
          {:page, id} -> [id]
          {:block, id} -> List.wrap(nearest[id])
        end)
        |> Enum.uniq()

      {block_id, pages}
    end)
  end

  # For each block, the nearest page among itself and its ancestors; one query per tree level.
  defp nearest_pages(workspace_id, block_ids) do
    walk(workspace_id, Map.new(Enum.uniq(block_ids), &{&1, &1}), %{})
  end

  # `pending` maps each start block to the ancestor being looked at.
  defp walk(_workspace_id, pending, found) when map_size(pending) == 0, do: found

  defp walk(workspace_id, pending, found) do
    ids = pending |> Map.values() |> Enum.uniq()

    rows =
      Repo.all(
        from b in Block,
          where: b.workspace_id == ^workspace_id and b.id in ^ids,
          select: {b.id, {b.type, b.parent_id}}
      )
      |> Map.new()

    {pending, found} =
      Enum.reduce(pending, {%{}, found}, fn {start, current}, {pending, found} ->
        case rows[current] do
          {type, _parent} when type in @page_types -> {pending, Map.put(found, start, current)}
          {_type, parent} when is_binary(parent) -> {Map.put(pending, start, parent), found}
          _none -> {pending, found}
        end
      end)

    walk(workspace_id, pending, found)
  end
end
