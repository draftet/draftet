defmodule Backend.Tables.Changes do
  @moduledoc """
  The table change log (`table_changes`), written by database triggers in the transaction of
  every write to table rows, values, fields or options. Entries name the rows that changed
  (`rows`), whose row block changed (`meta`), or whose values of one field changed (`cells`), or
  say that the schema changed (`schema`); readers re-read the current state of just that.

  Readers keep a cursor. A load takes one before it reads anything (`position/1`), and every
  read returns the next. It is exact, `{:after, last_id, running, xmax}`: the newest entry of
  the table visible to the read, the transactions listed as running in its snapshot, and the
  snapshot's `xmax` (transactions from `xmax` on were invisible to it but are not listed). An
  entry the read did not see has a higher id or was written by one of those transactions: ids
  come from a sequence, so an older invisible entry belongs to a transaction that was running
  during the read. The next read returns exactly the new entries, however long a transaction
  stays open.

  Older cursors of devices are `{:xmin, xmin}`: the oldest transaction still running when the
  load started. Everything from that transaction on is read, so changes the load already had
  come again. Transaction ids are shared by all databases of the Postgres server, so one left
  open in any of them holds `xmin` back.
  """

  alias Backend.Repo

  @doc """
  Changes of a table not read yet at `cursor`: `{cursor, xmin, changes}`, where `changes` has

    * `schema?` - whether fields or options changed
    * `rows` - rows to re-read whole
    * `meta` - rows whose block changed, apart from `rows`
    * `cells` - `%{field_id => rows}` whose values of that field changed, apart from `rows`
    * `positions` - `%{view_id => rows}` whose place in that view's manual order changed

  Row and field ids are 16-byte binaries. `xmin` is the oldest transaction running at the
  read, the watermark a snapshot of the result can be restored from. `others_only: true` leaves
  out the changes of the current transaction.
  """
  def since(table_id, cursor, opts \\ []) do
    {condition, params} =
      case cursor do
        {:xmin, xmin} ->
          {"change.xid >= $2::text::xid8", [Integer.to_string(xmin)]}

        {:after, last_id, running, xmax} ->
          {"(change.id > $2 OR change.xid = ANY($3::text[]::xid8[]) OR change.xid >= $4::text::xid8)",
           [last_id, Enum.map(running, &Integer.to_string/1), Integer.to_string(xmax)]}
      end

    %{rows: rows} =
      Repo.query!(
        """
        WITH snapshot AS (SELECT pg_current_snapshot() AS s)
        SELECT pg_snapshot_xmin(s)::text::bigint, pg_snapshot_xmax(s)::text::bigint,
               ARRAY(SELECT xid::text::bigint FROM pg_snapshot_xip(s) AS xid),
               (SELECT max(id) FROM table_changes WHERE table_id = $1),
               change.kind, change.field_id, change.row_ids
        FROM snapshot
        LEFT JOIN table_changes AS change ON change.table_id = $1 AND #{condition}
          #{if opts[:others_only], do: "AND change.xid IS DISTINCT FROM pg_current_xact_id_if_assigned()"}
        ORDER BY change.id
        """,
        [Ecto.UUID.dump!(table_id) | params],
        timeout: :infinity
      )

    [[xmin, xmax, running, last_id | _] | _] = rows

    empty = %{schema?: false, rows: MapSet.new(), meta: MapSet.new(), cells: %{}, positions: %{}}

    changes =
      Enum.reduce(rows, empty, fn
        [_, _, _, _, "schema", _field, _ids], acc ->
          %{acc | schema?: true}

        [_, _, _, _, "rows", _field, ids], acc ->
          %{acc | rows: MapSet.union(acc.rows, MapSet.new(ids))}

        [_, _, _, _, "meta", _field, ids], acc ->
          %{acc | meta: MapSet.union(acc.meta, MapSet.new(ids))}

        [_, _, _, _, "cells", field, ids], acc ->
          %{
            acc
            | cells:
                Map.update(acc.cells, field, MapSet.new(ids), &MapSet.union(&1, MapSet.new(ids)))
          }

        [_, _, _, _, "positions", view, ids], acc ->
          %{
            acc
            | positions:
                Map.update(
                  acc.positions,
                  view,
                  MapSet.new(ids),
                  &MapSet.union(&1, MapSet.new(ids))
                )
          }

        [_, _, _, _, nil, nil, nil], acc ->
          acc
      end)

    # Rows re-read whole need nothing else.
    whole = changes.rows

    cells =
      for {field, ids} <- changes.cells,
          ids = MapSet.difference(ids, whole),
          MapSet.size(ids) > 0,
          into: %{},
          do: {field, MapSet.to_list(ids)}

    previous_id =
      case cursor do
        {:after, id, _running, _xmax} -> id
        {:xmin, _xmin} -> 0
      end

    {{:after, max(last_id || 0, previous_id), running, xmax}, xmin,
     %{
       schema?: changes.schema?,
       rows: MapSet.to_list(whole),
       meta: changes.meta |> MapSet.difference(whole) |> MapSet.to_list(),
       cells: cells,
       positions: Map.new(changes.positions, fn {view, ids} -> {view, MapSet.to_list(ids)} end)
     }}
  end

  @doc """
  The exact cursor of the current snapshot for a table (`since/2` from it returns what commits
  after): in a repeatable-read transaction, of the transaction's snapshot.
  """
  def position(table_id) do
    [[xmax, running, last_id]] =
      Repo.query!(
        """
        WITH snapshot AS (SELECT pg_current_snapshot() AS s)
        SELECT pg_snapshot_xmax(s)::text::bigint,
               ARRAY(SELECT xid::text::bigint FROM pg_snapshot_xip(s) AS xid),
               (SELECT max(id) FROM table_changes WHERE table_id = $1)
        FROM snapshot
        """,
        [Ecto.UUID.dump!(table_id)]
      ).rows

    {:after, last_id || 0, running, xmax}
  end

  @doc """
  The exact cursor of now for every table: what any table's `since/2` from it returns committed
  after (ids come from one sequence, so the newest of all tables bounds each one's).
  """
  def position do
    [[xmax, running, last_id]] =
      Repo.query!("""
      WITH snapshot AS (SELECT pg_current_snapshot() AS s)
      SELECT pg_snapshot_xmax(s)::text::bigint,
             ARRAY(SELECT xid::text::bigint FROM pg_snapshot_xip(s) AS xid),
             (SELECT max(id) FROM table_changes)
      FROM snapshot
      """).rows

    {:after, last_id || 0, running, xmax}
  end

  @doc "The PubSub topic of a table's changes: `{:table_changed, table_id}` after a commit."
  def topic(table_id), do: "table_changes:" <> table_id

  @doc "Tells those following a table (`topic/1`) that it changed."
  def notify_changed(table_id),
    do: Phoenix.PubSub.broadcast(Backend.PubSub, topic(table_id), {:table_changed, table_id})

  @doc "How long entries are kept, in hours: devices keeping a table catch up from them."
  def retention_hours, do: config(:retention_hours, 30 * 24)

  @doc false
  def config(key, default),
    do: :backend |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)

  @doc "Deletes changes older than `hours`."
  def prune(hours) do
    Repo.query!(
      "DELETE FROM table_changes WHERE inserted_at < now() - make_interval(hours => $1)",
      [hours],
      timeout: :infinity
    ).num_rows
  end
end
