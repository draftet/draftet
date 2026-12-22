defmodule Backend.LiveQueries.Matching do
  @moduledoc """
  Whether writes may have changed what a query read (`Backend.LiveQueries.read_set/4`): the live
  queries' server runs again the queries they hit (`Backend.LiveQueries.Server`), and a
  function's mutation that read something written since it started runs again
  (`Backend.Functions`), as Convex checks read sets against its write log.

  A change hits a read set when it changes a row it read, a row its computed rollups read, the
  schema of either table, or a row that could now be in it: one meeting its equality conditions
  and, for a page read through an index or pinned to a range, whose key now falls in it.
  """

  alias Backend.{LiveQueries, Repo}
  alias Backend.Tables.{RowIndexes, RowQuery}

  # More changed rows than this in one table hit its reads without looking at the rows.
  @max_checked_rows 1_000

  @doc """
  A table's changes (`Backend.Tables.Changes.since/2`) as matching takes them:
  `%{schema?, rows: MapSet, views}`.
  """
  def summarize(changes) do
    rows =
      [changes.rows, changes.meta | Map.values(changes.cells)]
      |> Enum.reduce(MapSet.new(), &MapSet.union(&2, MapSet.new(&1)))

    %{schema?: changes.schema?, rows: rows, views: Map.keys(changes.positions)}
  end

  @doc "A read set's parts, each by its own key: a function's reads are several."
  def parts(key, %{parts: parts}),
    do: parts |> Enum.with_index() |> Enum.map(fn {part, at} -> {{key, at}, part} end)

  def parts(key, read), do: [{key, read}]

  @doc """
  What deciding whether `changed` (by table) hits `reads` (`[{key, read set}]`) needs to look
  up, in one statement per kind: the changed rows' cells and keys as they are now.
  """
  def prepare(changed, reads),
    do: %{cells: load_cells(changed, reads), entering: load_entering(changed, reads)}

  @doc "Whether any of `reads` (`[{key, read set}]`) is hit by `changed`."
  def any_hit?(reads, changed) do
    prepared = prepare(changed, reads)
    Enum.any?(reads, fn {key, read} -> hit?(key, read, changed, prepared) end)
  end

  # Stored cells of the changed rows not on the page of a query with equality conditions.
  defp load_cells(changed, reads) do
    ids =
      for {_key, %{equalities: [_ | _]} = read} <- reads,
          %{rows: rows} = changed[read.table_id] || %{rows: MapSet.new()},
          MapSet.size(rows) <= @max_checked_rows,
          id <- MapSet.difference(rows, read.rows),
          uniq: true,
          do: id

    if ids == [] do
      %{}
    else
      Repo.query!("SELECT id, cell_values FROM table_rows WHERE id = ANY($1)", [ids]).rows
      |> Map.new(fn [id, cells] -> {id, cells} end)
    end
  end

  # The changed rows off each page that may be on it now, by query: `:all` when unknown.
  defp load_entering(changed, reads) do
    {pinned, indexed} =
      Enum.split_with(reads, fn {_key, read} -> match?(%{pinned: _}, Map.get(read, :range)) end)

    Map.merge(load_index_entering(changed, indexed), load_pinned_entering(changed, pinned))
  end

  # A pinned page covers its range of the query's order (`Backend.LiveQueries`): the changed
  # rows that are in it now, by the query's filter and order. One statement per page.
  defp load_pinned_entering(changed, reads) do
    for {key, %{range: %{pinned: {table, view, user, params}}} = read} <- reads,
        %{rows: rows} <- [changed[read.table_id]],
        off_page = MapSet.difference(rows, read.rows),
        MapSet.size(off_page) > 0 and MapSet.size(off_page) <= @max_checked_rows,
        into: %{} do
      ids = Enum.map(off_page, &Ecto.UUID.load!/1)

      try do
        held = RowQuery.page_holds(table, view, user, params, ids)
        {key, MapSet.new(held, &Ecto.UUID.dump!/1)}
      rescue
        _error -> {key, :all}
      end
    end
  end

  # For queries whose page covers a range of an index: the changed rows off the page with a key
  # in it now, `:all` when the index is gone. One statement per index.
  defp load_index_entering(changed, reads) do
    reads
    |> Enum.flat_map(fn {key, read} ->
      with %{} = range <- Map.get(read, :range),
           %{rows: rows} <- changed[read.table_id],
           off_page = MapSet.difference(rows, read.rows),
           size when size > 0 and size <= @max_checked_rows <- MapSet.size(off_page) do
        [{range.index_id, {key, range, off_page}}]
      else
        _ -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {index_id, reads} ->
      ids = reads |> Enum.flat_map(fn {_, _, off_page} -> off_page end) |> Enum.uniq()

      case RowIndexes.entering(index_id, ids, Enum.map(reads, &elem(&1, 1))) do
        :dropped ->
          Enum.map(reads, fn {key, _, _} -> {key, :all} end)

        {:ok, found} ->
          reads
          |> Enum.with_index(1)
          |> Enum.map(fn {{key, _, _}, position} ->
            {key, Map.get(found, position, MapSet.new())}
          end)
      end
    end)
    |> Map.new()
  end

  def hit?(key, read, changed, %{cells: cells, entering: entering}) do
    base_hit? =
      case changed[read.table_id] do
        nil ->
          false

        %{schema?: true} ->
          true

        %{rows: rows, views: views} ->
          (read.view_id && Ecto.UUID.dump!(read.view_id) in views) ||
            not MapSet.disjoint?(rows, read.rows) ||
            could_enter?(
              MapSet.difference(rows, read.rows),
              read,
              # Cells are loaded only when the table's changed rows are few enough.
              if(MapSet.size(rows) > @max_checked_rows, do: :unknown, else: cells),
              Map.get(entering, key)
            )
      end

    base_hit? ||
      Enum.any?(read.related, fn {table_id, ids} ->
        case changed[table_id] do
          nil -> false
          %{schema?: true} -> true
          %{rows: rows} -> not MapSet.disjoint?(rows, ids)
        end
      end)
  end

  # Whether a changed row off the page may now be in it: any row may, unless the query's
  # equality conditions, its page's range (the rows in it, `entering`) or the ids it read
  # rule it out.
  defp could_enter?(rows, read, cells, entering) do
    rows = if is_struct(entering, MapSet), do: MapSet.intersection(rows, entering), else: rows
    rows = if only = Map.get(read, :only), do: MapSet.intersection(rows, only), else: rows

    cond do
      MapSet.size(rows) == 0 -> false
      read.equalities == [] -> true
      cells == :unknown -> true
      true -> Enum.any?(rows, &LiveQueries.matches?(Map.get(cells, &1, %{}), read.equalities))
    end
  end
end
