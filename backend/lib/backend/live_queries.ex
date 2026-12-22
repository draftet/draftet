defmodule Backend.LiveQueries do
  @moduledoc """
  Live table queries: a client subscribes to a page of a table's rows (a view's query) and gets
  the page again whenever a committed write may have changed it.

  Each run of a query records what it read (`read_set/4`): the rows of the page, whether rows
  after it exist, the conditions every row of the result must meet for equality (`Stage =
  Done`, `Tags contain X`), and the linked rows its computed rollups read, by table. The
  workspace's server (`Backend.LiveQueries.Server`) reads the table change log
  (`Backend.Tables.Changes`) after every commit and re-runs only the queries a change hits:

    * a change of a row of the page, of a row it reads through a computed rollup, or of the
      schema of either table;
    * a change of another row of the table that could now be in the page: one that meets the
      equality conditions (rows that don't can't be in the result, whatever else changed)
      and, for a page read through an index with rows after it, whose key now falls within
      the keys the page covers (a row sorted after the page's last row can't enter it).

  So a write re-runs the queries it could change, not every query of its table: on a table of
  messages watched by 10,000 people, each for their channel, a new message re-runs the queries
  of its channel. A query re-runs at most once at a time; changes during a run re-run it once
  more after. Each run reads one page however many rows changed.

  Stored rollups are values of their rows (`Backend.Tables.Rollups`): their changes are changes
  of the page's rows.
  """

  alias Backend.Blocks.Block
  alias Backend.LiveQueries.Server
  alias Backend.Repo
  alias Backend.Tables
  alias Backend.Tables.{Field, RowQuery}

  @max_limit 200

  @doc """
  Subscribes `owner` to the query `id` of `user`: `%{"tableId", "viewId", "filter",
  "orderBy", "limit", "cursor", "endCursor", "pin"}`, as the row query takes them.

  A page is a range of the query's order, as Convex's paginated queries are: from `cursor`
  (none: the start). With `"pin"`, its first run fixes its end where its rows end
  (`endCursor` in the result), and later runs read exactly that range: rows written into it
  join the page instead of pushing others into the next one, and a page grown past twice its
  limit says where to split it (`splitCursor`). The last page (no rows after it) has no end
  (`openEnd`): it takes every row after its start.

  `owner` gets its queries' results in transitions, `{:live_transition, %{queries: [{id,
  {:ok, result} | {:error, reason}}], syncs: [token], from: server}}`: every result of one
  transition is of one database snapshot, and only results that changed come
  (`Backend.LiveQueries.Server`). It's told which server that is,
  `{:live_queries_owner, workspace_id, server}`, when it first subscribes and when the
  workspace moves to another node; should that server stop otherwise, `owner` subscribes its
  queries again.
  A query that fails stays subscribed and may succeed later. Subscribing with an `id` the owner
  already uses replaces that query.
  """
  def subscribe(workspace_id, user, id, params, owner \\ self()),
    do: subscribe_all(workspace_id, user, [{id, params}], owner)

  @doc """
  Subscribes `owner` to several queries at once, `[{id, params}]` as `subscribe/5` takes them:
  their first results come in the same transition, as a client that reconnects needs.
  """
  def subscribe_all(workspace_id, user, queries, owner \\ self()) do
    queries =
      for {id, params} <- queries do
        {id, query(params)}
      end

    call(workspace_id, {:subscribe, owner, user, queries})
  end

  # The server may stop as it's called (it moved to another node): the call goes to the next.
  defp call(workspace_id, message, tries \\ 3) do
    workspace_id |> Server.ensure_started() |> GenServer.call(message)
  catch
    :exit, _reason when tries > 1 -> call(workspace_id, message, tries - 1)
  end

  # A function of an app (`Backend.Functions`), a page of rows through one of its views, or a
  # page of a table's rows.
  defp query(%{"function" => %{"appId" => app_id, "name" => name} = function})
       when is_binary(app_id) and is_binary(name) do
    embed_block_id =
      case function["embedBlockId"] do
        id when is_binary(id) and id != "" -> id
        _ -> nil
      end

    app =
      %{app_id: app_id, function: name, args: function["args"] || %{}}
      |> then(fn base ->
        if embed_block_id, do: Map.put(base, :embed_block_id, embed_block_id), else: base
      end)

    %{app: app, params: %{}}
  end

  defp query(%{"groupByFieldId" => group_field_id} = params)
       when is_binary(group_field_id) and group_field_id != "" do
    %{
      table_id: Map.fetch!(params, "tableId"),
      kind: :groups,
      params:
        params
        |> Map.take(~w(viewId groupByFieldId filter orderBy groupOrder hideEmptyGroups))
        |> Map.put(
          "perGroupLimit",
          params |> Map.get("perGroupLimit", Map.get(params, "limit", 25)) |> clamp_limit()
        )
    }
  end

  defp query(params) do
    %{
      table_id: Map.fetch!(params, "tableId"),
      params:
        params
        |> Map.take(~w(viewId filter orderBy cursor endCursor openEnd pin))
        |> Map.put("limit", params |> Map.get("limit", 50) |> clamp_limit())
    }
  end

  @doc """
  Asks for a transition that starts now: `token` comes back in its `syncs`, after its results.
  Every write committed before this call is in that transition's snapshot, so a client that
  calls it after a write knows when its queries show the write (Convex's mutations resolve
  likewise, once the query results reflect them).
  """
  def sync(workspace_id, token, owner \\ self()) do
    workspace_id
    |> Server.ensure_started()
    |> GenServer.cast({:sync, owner, token})
  end

  @doc "Ends the query `id` of `owner`."
  def unsubscribe(workspace_id, id, owner \\ self()) do
    case Server.whereis(workspace_id) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:unsubscribe, owner, id})
    end
  end

  @doc "Writes to the workspace's tables committed: its queries check the change log."
  def changed(workspace_id) do
    case Server.whereis(workspace_id) do
      nil -> :ok
      pid -> GenServer.cast(pid, :changed)
    end
  end

  defp clamp_limit(limit) when is_integer(limit), do: limit |> max(1) |> min(@max_limit)

  defp clamp_limit(limit) when is_binary(limit) do
    case Integer.parse(limit) do
      {value, ""} -> clamp_limit(value)
      _ -> 50
    end
  end

  defp clamp_limit(_limit), do: 50

  @doc """
  Runs a query for `user`: `{:ok, result, read_set}`, `:forbidden`, or `{:error, message}`.
  """
  def run(user, %{app: %{app_id: app_id, function: name, args: args} = app}),
    do:
      Backend.Functions.query(user, app_id, name, args,
        embed_block_id: Map.get(app, :embed_block_id)
      )

  def run(user, %{table_id: table_id, kind: :groups, params: params}) do
    table = Repo.get(Block, table_id)

    if is_nil(table) or table.type != :table or not table.alive do
      {:error, "not a table"}
    else
      case Tables.query_groups_for_user(table, params, user) do
        {:ok, result} ->
          {:ok, result, groups_read_set(table, params, result, user)}

        :forbidden ->
          :forbidden
      end
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError, Backend.Tables.TooSlow] ->
      {:error, Exception.message(error)}
  end

  def run(user, %{table_id: table_id, params: params}) do
    table = Repo.get(Block, table_id)

    if is_nil(table) or table.type != :table or not table.alive do
      {:error, "not a table"}
    else
      case Tables.query_rows_for_user(table, params, user) do
        {:ok, result} ->
          {:ok, Tables.client_payload(result), read_set(table, params, result, user)}

        :forbidden ->
          :forbidden
      end
    end
  rescue
    error in [ArgumentError, Ecto.NoResultsError, Backend.Tables.TooSlow] ->
      {:error, Exception.message(error)}
  end

  defp groups_read_set(%Block{} = table, params, result, user) do
    fields = Tables.table_fields(table.workspace_id, table.id)

    view =
      if id = params["viewId"],
        do: Tables.ReadCache.fetch({:block, id}, fn -> Repo.get(Block, id) end)

    normalized = RowQuery.normalize(params, fields, view, user)

    row_ids =
      result.groups
      |> Enum.flat_map(& &1.rows)
      |> Enum.map(& &1.id)
      |> Enum.uniq()

    %{
      table_id: table.id,
      view_id: params["viewId"],
      rows: MapSet.new(row_ids, &Ecto.UUID.dump!/1),
      only: nil,
      more?: true,
      equalities: equalities(normalized.filter),
      range: nil,
      related: related(table, fields, row_ids)
    }
  end

  @doc """
  What a run read: `%{table_id, view_id, rows, more?, equalities, range, related}`, row ids as
  the change log has them (16-byte binaries); `range` the keys of the index the page covers,
  if it was read through one with rows after it; `related` maps tables to the rows read from
  them.
  """
  def read_set(%Block{} = table, params, result, user \\ nil) do
    fields = Tables.table_fields(table.workspace_id, table.id)

    view =
      if id = params["viewId"],
        do: Tables.ReadCache.fetch({:block, id}, fn -> Repo.get(Block, id) end)

    normalized = RowQuery.normalize(params, fields, view, user)
    row_ids = Enum.map(result.rows, & &1.id)

    %{
      table_id: table.id,
      view_id: params["viewId"],
      rows: MapSet.new(row_ids, &Ecto.UUID.dump!/1),
      # Rows read by id: no other row can enter it.
      only: only(params),
      more?: result.page.hasMore,
      equalities: equalities(normalized.filter),
      range: range(table, view, user, params, result),
      related: related(table, fields, row_ids)
    }
  end

  defp only(%{"rowIds" => ids}) when is_list(ids),
    do: for(id <- ids, {:ok, id} <- [Ecto.UUID.dump(id)], into: MapSet.new(), do: id)

  defp only(_params), do: nil

  # A pinned page covers its range of the query's order, from its cursor to its end (or the
  # end of the query): a row may enter it only with keys in between, whatever reads it.
  defp range(table, view, user, %{"endCursor" => _} = params, _result),
    do: %{pinned: {table, view, user, params}}

  defp range(table, view, user, %{"openEnd" => true} = params, _result),
    do: %{pinned: {table, view, user, params}}

  # A page's first run pins it where it ended (`Backend.LiveQueries.Server`).
  defp range(table, view, user, %{"pin" => true} = params, %{page: page} = result) do
    params =
      if page.hasMore and page.nextCursor,
        do: Map.put(params, "endCursor", page.nextCursor),
        else: Map.put(params, "openEnd", true)

    range(table, view, user, params, result)
  end

  # A page read through an index with rows after it: the keys it covers, as the read found
  # them (`RowIndexes.page_range/2`). Without rows after it, any row the index finds may enter.

  defp range(_table, _view, _user, _params, result), do: Map.get(result, :index_range)

  # The conditions of a filter every matching row meets (its top-level "and"), that a row's
  # stored cells decide: `{field_id, test}`.
  defp equalities(nil), do: []

  defp equalities(%{group: "and", conditions: conditions}),
    do: Enum.flat_map(conditions, &equality/1)

  defp equalities(%{group: "or"}), do: []
  defp equalities(condition), do: equality(condition)

  defp equality(%{field: %Field{type: type, id: id}, operator: "equals", value: value})
       when type in [:select, :status, :boolean] and not is_nil(value),
       do: [{id, {:equals, value}}]

  defp equality(%{field: %Field{type: type, id: id}, operator: "in", value: values})
       when type in [:select, :status] and is_list(values),
       do: [{id, {:in, values}}]

  defp equality(%{field: %Field{type: type, id: id}, operator: "contains", value: value})
       when type in [:multi_select, :person] and is_binary(value),
       do: [{id, {:contains, value}}]

  defp equality(_condition), do: []

  @doc "Whether a row's stored cells (`cell_values`) meet the equality conditions."
  def matches?(cells, equalities) do
    Enum.all?(equalities, fn {field_id, test} -> meets?(Map.get(cells, field_id), test) end)
  end

  defp meets?(cell, {:equals, value}) when is_boolean(value), do: (cell || false) == value
  defp meets?(cell, {:equals, value}), do: cell == value
  defp meets?(cell, {:in, values}), do: cell in values
  defp meets?(cell, {:contains, value}) when is_list(cell), do: value in cell
  defp meets?(_cell, {:contains, _value}), do: false

  # The rows computed rollups of the page read, by table: the rows its rows link to.
  defp related(_table, _fields, []), do: %{}

  defp related(table, fields, row_ids) do
    by_id = Map.new(fields, &{&1.id, &1})

    relations =
      for field <- fields,
          field.type == :rollup,
          relation = by_id[field.config["relationFieldId"]],
          relation && is_binary(relation.config["targetTableId"]),
          uniq: true,
          do: relation

    if relations == [] do
      %{}
    else
      Repo.query!(
        """
        SELECT field.target::text, array_agg(DISTINCT target.id::uuid)
        FROM table_rows AS row,
          unnest($3::text[], $4::text[]) AS field(id, target),
          jsonb_array_elements_text(row.cell_values -> field.id) AS target(id)
        WHERE row.workspace_id = $1 AND row.table_id = $2 AND row.id = ANY($5)
          AND jsonb_typeof(row.cell_values -> field.id) = 'array'
        GROUP BY field.target
        """,
        [
          Ecto.UUID.dump!(table.workspace_id),
          Ecto.UUID.dump!(table.id),
          Enum.map(relations, & &1.id),
          Enum.map(relations, & &1.config["targetTableId"]),
          Enum.map(row_ids, &Ecto.UUID.dump!/1)
        ]
      ).rows
      |> Map.new(fn [table_id, ids] -> {table_id, MapSet.new(ids)} end)
      # The related table's schema matters even when the page links to none of its rows.
      |> then(fn related ->
        Enum.reduce(
          relations,
          related,
          &Map.put_new(&2, &1.config["targetTableId"], MapSet.new())
        )
      end)
    end
  end
end
