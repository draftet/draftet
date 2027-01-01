defmodule Backend.Functions.Database do
  @moduledoc """
  `ctx.db` of an app's functions (`Backend.Functions`): the reads and writes a call makes,
  answered in batches in the calling process, so they run in its snapshot or transaction.

  A function names a table by its bound alias (or id / title) on the app (`ctx.db.query("projects")`):
  it reads and writes with the app's user access (automatic for app-owned tables, or shared for
  linked workspace tables). A row is a document:
  `%{"_id", "_creationTime", field name => value}`, options by name, people and linked rows by
  id, a date without a time as `YYYY-MM-DD`.

    * `query`: `withIndex(name, q => q.eq(..).gte(..))` reads a range of one of the table's
      indexes (`Backend.Tables.RowIndexes`): equal values for its first fields, bounds on the
      next, ordered by the rest; without an index, by creation time. Pages of up to 200 rows,
      with a cursor.
    * `get`: a row by id from any table bound to the app.
    * `insert`, `patch`, `delete`: mutations only.

  Each read adds its read set (`Backend.LiveQueries.read_set/4`) to what the call read; a row
  read by id that isn't there too, so its insert is a change to what was read.

  A mutation's writes wait in `pending` until it commits, as Convex's write set does: by row,
  what it ends as (inserted with its creation time, the values it sets, or deleted), not the
  writes that led there. Each batch of reads runs in a transaction they're written in, then
  rolled back, so the reads see them through the same queries everything else does.
  """

  import Ecto.Query

  alias Backend.{Events, LiveQueries, PageWrites, Repo, Tables}
  alias Backend.Blocks.Block
  alias Backend.Functions.{Cache, Conflict}
  alias Backend.Tables.RowIndexes

  @page 200

  # Convex's limits on a call: rows and data read, rows and data written (`:function_limits`
  # sets others).
  @limits %{read_rows: 32_000, written_rows: 16_000, bytes: 16 * 1024 * 1024}

  # Convex's limits on a document: its size and the values in a list.
  @max_row_bytes 1024 * 1024
  @max_list 8192

  defp allowed(key),
    do: Map.get(Application.get_env(:backend, :function_limits, %{}), key, @limits[key])

  @doc """
  What a call of an app (`Backend.Apps.open/2`) reads and writes through: the app's user and
  the tables bound to the app (`%{alias, table}`).
  """
  def start(%{block: %Block{} = block, user: app_user}, caller, kind) do
    bindings =
      Cache.fetch({:app_tables, block.id}, fn ->
        listed = Backend.Apps.bound_tables(block)
        ids = Enum.map(listed, & &1["tableId"])

        by_id =
          if ids == [] do
            %{}
          else
            Repo.all(
              from table in Block,
                where:
                  table.id in ^ids and table.type == :table and table.alive and
                    table.workspace_id == ^block.workspace_id
            )
            |> Map.new(&{&1.id, &1})
          end

        for %{"alias" => alias_name, "tableId" => id} <- listed,
            table = by_id[id],
            not is_nil(table),
            do: %{alias: alias_name, table: table}
      end)

    %{
      user: app_user,
      app_block_id: block.id,
      caller_id: caller && caller.id,
      workspace_id: block.workspace_id,
      kind: kind,
      bindings: bindings,
      fields: %{},
      reads: [],
      # A mutation's writes until it commits (`Backend.Functions`): by row id,
      # `%{table_id, name, new?, deleted?, created_at, cells: %{field id => value}}`,
      # and the rows in the order first written.
      pending: %{},
      written: [],
      # Rows its reads returned, by id: the binding they came through.
      known: %{},
      # What it read and wrote so far, against the limits.
      read_rows: 0,
      read_bytes: 0,
      written_bytes: 0,
      unwritten: [],
      speculating?: false,
      speculated_rows: MapSet.new()
    }
  end

  @doc """
  The operations that make a mutation's writes (`pending`), as the app's writes are: per row,
  its creation, its cells as they end, or its deletion. Written in `with_creation_times/2`.
  """
  # Every new row first, so a cell may link to a row inserted after its own; deletions last.
  def operations(state) do
    rows = state.written |> Enum.reverse() |> Enum.map(&{&1, state.pending[&1]})

    for({id, %{new?: true, deleted?: false} = row} <- rows, do: create_operation(state, row, id)) ++
      for({id, %{deleted?: false} = row} <- rows, op <- cell_operations(state, row, id), do: op) ++
      for {id, %{new?: false, deleted?: true} = row} <- rows,
          do: delete_operation(state, row.table_id, id)
  end

  defp row_operations(state, row_id) do
    row = state.pending[row_id]

    cond do
      row.new? and row.deleted? ->
        []

      row.deleted? ->
        [delete_operation(state, row.table_id, row_id)]

      row.new? and MapSet.member?(state.speculated_rows, row_id) ->
        cell_operations(state, row, row_id)

      row.new? ->
        [create_operation(state, row, row_id) | cell_operations(state, row, row_id)]

      true ->
        cell_operations(state, row, row_id)
    end
  end

  @doc """
  Runs `fun`, which writes the mutation's rows (`operations/1`), giving the rows it inserts the
  creation time it read them with.
  """
  def with_creation_times(state, fun) do
    times =
      for {id, %{new?: true, deleted?: false, created_at: at}} <- state.pending,
          into: %{},
          do: {id, at}

    Tables.with_creation_times(times, fun)
  end

  @doc """
  Answers a batch of calls, in order: `{results, state}`. A mutation's batch runs in a
  transaction its writes so far are written in, then rolled back: it reads what it wrote, and
  nothing is held between batches, while its JavaScript runs. Writes it may no longer make
  raise `Backend.Functions.Conflict`: what it read changed.
  """
  def answer(calls, %{kind: "mutation"} = state) do
    if sees_pending?(calls, state),
      do: answer_in_transaction(calls, state),
      else: answer_each(calls, %{state | unwritten: []})
  end

  def answer(calls, state), do: answer_each(calls, state)

  defp answer_in_transaction(calls, state) do
    {:error, {:answered, results, state}} =
      Events.transaction(fn ->
        state = %{
          state
          | unwritten: operations(state),
            speculating?: true,
            speculated_rows: MapSet.new()
        }

        {results, state} = answer_each(calls, state)

        Repo.rollback(
          {:answered, results,
           %{state | unwritten: [], speculating?: false, speculated_rows: MapSet.new()}}
        )
      end)

    {results, state}
  end

  defp sees_pending?(calls, state) do
    written = for {_id, row} <- state.pending, into: MapSet.new(), do: row.table_id
    rows = MapSet.new(Map.keys(state.pending))

    Enum.reduce_while(calls, {written, rows}, fn call, {written, rows} ->
      if sees?(call, state, written, rows),
        do: {:halt, true},
        else: {:cont, {MapSet.put(written, written_table(call, state)), add_row(rows, call)}}
    end) == true
  end

  defp sees?(%{"op" => "insert"}, _state, _written, _rows), do: false
  defp sees?(%{"op" => "files_upload_url"}, _state, _written, _rows), do: false

  defp sees?(%{"op" => "query", "table" => name}, state, written, _rows) do
    case known_binding(state, name) do
      nil -> false
      %{table: table} -> MapSet.member?(written, table.id)
    end
  end

  defp sees?(%{"op" => op, "id" => id}, state, written, rows)
       when op in ["patch", "delete", "get"] do
    cond do
      MapSet.member?(rows, id) ->
        true

      binding = state.known[id] ->
        op == "get" and MapSet.member?(written, binding.table.id)

      true ->
        MapSet.size(written) > 0
    end
  end

  defp sees?(_call, _state, _written, _rows), do: true

  defp written_table(%{"op" => "insert", "table" => name}, state),
    do: with(%{table: table} <- known_binding(state, name), do: table.id)

  defp written_table(%{"op" => op, "id" => id}, state) when op in ["patch", "delete"],
    do: with(%{table: table} <- state.known[id], do: table.id)

  defp written_table(_call, _state), do: nil

  defp add_row(rows, %{"op" => op, "id" => id}) when op in ["patch", "delete"],
    do: MapSet.put(rows, id)

  defp add_row(rows, _call), do: rows

  defp known_binding(state, name) do
    Enum.find(state.bindings, &(&1.alias == name)) ||
      Enum.find(state.bindings, &(&1.table.id == name)) ||
      Enum.find(state.bindings, &(&1.table.text == name))
  end

  # Gets issued together are read together (`get_all/2`).
  defp answer_each(calls, state) do
    calls
    |> Enum.chunk_by(&(&1["op"] == "get"))
    |> Enum.flat_map_reduce(state, fn
      [%{"op" => "get"}, _ | _] = gets, state ->
        try do
          gets |> Enum.map(& &1["id"]) |> get_all(state)
        catch
          {:refused, message} -> {Enum.map(gets, fn _ -> %{error: message} end), state}
        end

      calls, state ->
        Enum.map_reduce(calls, state, &answer_one/2)
    end)
  end

  defp answer_one(call, state) do
    # Only an insert or pure upload-token signing doesn't read.
    state = if call["op"] in ["insert", "files_upload_url"], do: state, else: flush!(state)

    try do
      {value, state} = call(call, state)
      {%{ok: value}, state}
    rescue
      error in [ArgumentError, KeyError] -> {%{error: Exception.message(error)}, state}
    catch
      {:refused, message} -> {%{error: message}, state}
    end
  end

  defp refuse(message), do: throw({:refused, message})

  ## Reads

  defp call(%{"op" => "files_upload_url"}, %{kind: "mutation"} = state) do
    {Backend.Apps.Uploads.issue_token(state.app_block_id, state.workspace_id, state.caller_id),
     state}
  end

  defp call(%{"op" => "files_upload_url"}, _state),
    do: refuse("generateUploadUrl is only available in mutations and actions")

  defp call(%{"op" => "query"} = call, state),
    do: Tables.ReadCache.with_cache(fn -> query(call, state) end)

  defp call(%{"op" => "get", "id" => id}, state) do
    case shown(state, id) do
      {nil, state} ->
        {nil, state}

      {{binding, payload}, state} ->
        {documents, state} = read_documents(state, payload)
        {List.first(documents), know(state, binding, documents)}
    end
  end

  ## Writes

  defp call(%{"op" => "insert", "table" => name, "doc" => doc}, %{kind: "mutation"} = state) do
    binding = binding!(state, name)
    {table, fields, state} = fields_for(state, binding)
    row_id = Ecto.UUID.generate()

    row = %{
      table_id: table.id,
      name: binding.alias,
      new?: true,
      deleted?: false,
      created_at: DateTime.utc_now() |> DateTime.truncate(:millisecond),
      cells: cells(doc, fields)
    }

    operations = [create_operation(state, row, row_id) | cell_operations(state, row, row_id)]
    {row_id, write!(state, row_id, row, operations)}
  end

  defp call(%{"op" => "patch", "id" => id, "doc" => doc}, %{kind: "mutation"} = state) do
    case shown_to_write(state, id) do
      {nil, _state} ->
        refuse("No row #{id}")

      {{binding, _payload}, state} ->
        {_table, fields, state} = fields_for(state, binding)
        row = pending(state, id, binding)
        cells = cells(doc, fields)
        operations = cell_operations(state, %{row | cells: cells}, id)
        {nil, write!(state, id, %{row | cells: Map.merge(row.cells, cells)}, operations)}
    end
  end

  defp call(%{"op" => "delete", "id" => id}, %{kind: "mutation"} = state) do
    case shown_to_write(state, id) do
      {nil, _state} ->
        refuse("No row #{id}")

      {{binding, _payload}, state} ->
        row = %{pending(state, id, binding) | deleted?: true}
        {nil, write!(state, id, row, [delete_operation(state, binding.table.id, id)])}
    end
  end

  defp call(%{"op" => op}, _state) when op in ["insert", "patch", "delete"],
    do: refuse("Only a mutation writes")

  defp call(_call, _state), do: refuse("Unknown database call")

  defp query(%{"table" => name} = call, state) do
    binding = binding!(state, name)
    {table, fields, state} = fields_for(state, binding)
    limit = min(max(call["limit"] || @page, 1), @page)

    params =
      %{"limit" => limit}
      |> Map.merge(range(table, fields, call))
      |> then(&if(is_binary(call["cursor"]), do: Map.put(&1, "cursor", call["cursor"]), else: &1))

    case Tables.query_rows_for_function(table, params, state.user) do
      {:ok, payload} ->
        {documents, state} = read_documents(state, payload)
        state = know(state, binding, documents)

        page = %{
          page: documents,
          isDone: not payload.page.hasMore,
          continueCursor: payload.page.nextCursor
        }

        {page, read(state, LiveQueries.read_set(table, params, payload, state.user))}

      :forbidden ->
        refuse("The app does not have access to table #{inspect(binding.alias)}")
    end
  end

  defp pending(state, id, binding) do
    Map.get(state.pending, id, %{
      table_id: binding.table.id,
      name: binding.alias,
      new?: false,
      deleted?: false,
      created_at: nil,
      cells: %{}
    })
  end

  defp write!(state, row_id, row, operations) do
    check_values!(operations, state)
    bytes = state.written_bytes + :erlang.external_size(operations)

    cond do
      :erlang.external_size(row.cells) > @max_row_bytes ->
        refuse("A row holds at most 1 MiB")

      not Map.has_key?(state.pending, row_id) and
          map_size(state.pending) >= allowed(:written_rows) ->
        refuse("Wrote more than #{allowed(:written_rows)} rows: write fewer in one mutation")

      bytes > allowed(:bytes) ->
        refuse("Wrote more than 16 MiB: write less in one mutation")

      true ->
        :ok
    end

    state = %{
      state
      | written_bytes: bytes,
        pending: Map.put(state.pending, row_id, row),
        written:
          if(Map.has_key?(state.pending, row_id),
            do: state.written,
            else: [row_id | state.written]
          )
    }

    case PageWrites.authorize(state.user, state.workspace_id, row_operations(state, row_id),
           reuse_access: true
         ) do
      :ok -> %{state | unwritten: state.unwritten ++ operations}
      {:error, _reason} -> refuse("The app cannot write to #{row.name}")
    end
  end

  defp check_values!(operations, state) do
    for %{"command" => "setTableCell", "args" => args} <- operations do
      field = Enum.find(state.fields[args["tableId"]], &(&1.id == args["fieldId"]))

      case Backend.Tables.CellValue.normalize(field.type, args["value"], field.config) do
        {:ok, _value} -> :ok
        {:error, message} -> refuse("#{field.name}: #{message}")
      end
    end
  end

  defp flush!(%{unwritten: []} = state), do: state
  defp flush!(%{speculating?: false} = state), do: %{state | unwritten: []}

  defp flush!(state) do
    if with_creation_times(state, fn -> apply!(state, state.unwritten) end) == :refused,
      do: raise(Conflict)

    speculated_rows =
      Enum.reduce(state.unwritten, state.speculated_rows, fn
        %{"command" => "createTableRow", "pointer" => %{"id" => row_id}}, acc ->
          MapSet.put(acc, row_id)

        _op, acc ->
          acc
      end)

    %{state | unwritten: [], speculated_rows: speculated_rows}
  rescue
    error in [ArgumentError, Ecto.NoResultsError, Ecto.InvalidChangesetError] ->
      raise Backend.Functions.Invalid, message: Exception.message(error)
  end

  defp create_operation(state, row, row_id) do
    %{
      "command" => "createTableRow",
      "pointer" => %{"table" => "block", "id" => row_id, "workspaceId" => state.workspace_id},
      "path" => [],
      "args" => %{"tableId" => row.table_id}
    }
  end

  defp delete_operation(state, table_id, row_id) do
    %{
      "command" => "deleteTableRow",
      "pointer" => %{"table" => "block", "id" => row_id, "workspaceId" => state.workspace_id},
      "path" => [],
      "args" => %{"tableId" => table_id}
    }
  end

  defp cell_operations(state, row, row_id) do
    for {field_id, value} <- Enum.sort(row.cells) do
      %{
        "command" => "setTableCell",
        "pointer" => %{
          "table" => "table_cell",
          "id" => "#{row_id}:#{field_id}",
          "workspaceId" => state.workspace_id
        },
        "path" => [],
        "args" => %{
          "tableId" => row.table_id,
          "rowId" => row_id,
          "fieldId" => field_id,
          "value" => value
        }
      }
    end
  end

  defp apply!(state, operations) do
    case PageWrites.apply_speculatively(state.user, state.workspace_id, operations,
           reuse_access: true
         ) do
      :ok -> :ok
      {:error, _reason} -> :refused
    end
  end

  ## Bound tables

  defp binding!(state, name) do
    known_binding(state, name) ||
      refuse(
        "The app has no bound table #{inspect(name)}: bound tables are #{Enum.map_join(state.bindings, ", ", &inspect(&1.alias))}"
      )
  end

  defp fields_for(state, %{table: %{id: table_id} = table}) do
    case state.fields do
      %{^table_id => fields} ->
        {table, fields, state}

      _ ->
        fields =
          Cache.fetch({:table_fields, table.id}, fn ->
            {_fields, serialized} = Tables.sync_fields(table.workspace_id, table.id)
            serialized
          end)

        {table, fields, %{state | fields: Map.put(state.fields, table.id, fields)}}
    end
  end

  defp shown(state, id), do: Tables.ReadCache.with_cache(fn -> find_shown(state, id) end)

  defp shown_to_write(state, id) do
    with %{table: _} = binding <- state.known[id],
         false <- Map.has_key?(state.pending, id) do
      {{binding, nil}, state}
    else
      _ -> shown(state, id)
    end
  end

  defp find_shown(state, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        bindings =
          case Repo.one(from(b in Block, where: b.id == ^id, select: b.parent_id)) do
            nil ->
              state.bindings

            table_id ->
              Enum.filter(state.bindings, &(&1.table.id == table_id))
          end

        Enum.reduce_while(bindings, {nil, state}, fn binding, {nil, state} ->
          params = %{"rowIds" => [id], "limit" => 1}

          case Tables.query_rows_for_function(binding.table, params, state.user) do
            {:ok, payload} ->
              state =
                read(state, LiveQueries.read_set(binding.table, params, payload, state.user))

              if payload.rows == [],
                do: {:cont, {nil, state}},
                else: {:halt, {{binding, payload}, state}}

            :forbidden ->
              {:cont, {nil, state}}
          end
        end)

      :error ->
        {nil, state}
    end
  end

  defp read(state, read), do: %{state | reads: [read | state.reads]}

  defp know(%{kind: "mutation"} = state, binding, documents),
    do: %{state | known: Enum.into(documents, state.known, &{&1["_id"], binding})}

  defp know(state, _binding, _documents), do: state

  defp get_all(ids, state) do
    state = flush!(state)

    Tables.ReadCache.with_cache(fn ->
      valid = for id <- ids, {:ok, id} <- [Ecto.UUID.cast(id)], uniq: true, do: id

      tables =
        Repo.all(from(b in Block, where: b.id in ^valid, select: {b.id, b.parent_id}))
        |> Map.new()

      {found, state} =
        valid
        |> Enum.group_by(&Map.get(tables, &1))
        |> Enum.reduce({%{}, state}, fn {table_id, ids}, {found, state} ->
          bindings =
            if table_id,
              do: Enum.filter(state.bindings, &(&1.table.id == table_id)),
              else: state.bindings

          find_all(bindings, ids, found, state)
        end)

      {Enum.map(ids, &%{ok: Map.get(found, &1)}), state}
    end)
  end

  defp find_all([], _ids, found, state), do: {found, state}
  defp find_all(_bindings, [], found, state), do: {found, state}

  defp find_all([binding | bindings], ids, found, state) do
    {found, state} =
      ids
      |> Enum.chunk_every(@page)
      |> Enum.reduce({found, state}, fn chunk, {found, state} ->
        params = %{"rowIds" => chunk, "limit" => length(chunk)}

        case Tables.query_rows_for_function(binding.table, params, state.user) do
          {:ok, payload} ->
            state = read(state, LiveQueries.read_set(binding.table, params, payload, state.user))
            {documents, state} = read_documents(state, payload)
            {Enum.into(documents, found, &{&1["_id"], &1}), know(state, binding, documents)}

          :forbidden ->
            {found, state}
        end
      end)

    find_all(bindings, Enum.reject(ids, &Map.has_key?(found, &1)), found, state)
  end

  ## Index ranges

  defp range(_table, fields, %{"index" => nil} = call) do
    created =
      Enum.find(fields, &(&1.type == :created_time)) || refuse("The table has no creation time")

    %{"orderBy" => [%{"fieldId" => created.id, "direction" => direction(call["order"], false)}]}
  end

  defp range(table, fields, %{"index" => name} = call) do
    index =
      RowIndexes.get(table.id, name) || refuse("#{table.text} has no index #{inspect(name)}")

    spec = RowIndexes.spec(index)
    eq = call["eq"] || []
    by_name = fn name -> field!(fields, name) end

    eq_fields = Enum.map(eq, fn [name, _value] -> by_name.(name) end)

    spec_ids =
      Enum.map(spec, fn
        {id, :desc} -> id
        id -> id
      end)

    unless Enum.map(eq_fields, & &1.id) == Enum.take(spec_ids, length(eq_fields)),
      do: refuse("eq names the first fields of #{name}, in order")

    rest = Enum.drop(spec, length(eq_fields))

    bounds =
      for bound <- [call["lower"], call["upper"]], bound do
        field = by_name.(bound["field"])

        unless match?([first | _] when first == field.id or first == {field.id, :desc}, rest),
          do: refuse("A bound is on the field of #{name} after those matched")

        condition(field, bound["op"], bound["value"])
      end

    conditions =
      Enum.zip_with(eq_fields, eq, fn field, [_name, value] -> condition(field, "eq", value) end) ++
        bounds

    order =
      for entry <- rest do
        {id, descending} =
          if match?({_, :desc}, entry), do: {elem(entry, 0), true}, else: {entry, false}

        %{"fieldId" => id, "direction" => direction(call["order"], descending)}
      end

    filter =
      case conditions do
        [] -> %{}
        [condition] -> %{"filter" => condition}
        conditions -> %{"filter" => %{"operator" => "and", "conditions" => conditions}}
      end

    Map.put(filter, "orderBy", order)
  end

  defp direction("desc", descending), do: if(descending, do: "asc", else: "desc")
  defp direction(_order, descending), do: if(descending, do: "desc", else: "asc")

  @operators %{
    "gt" => "greater_than",
    "gte" => "greater_than_or_equal",
    "lt" => "less_than",
    "lte" => "less_than_or_equal"
  }

  defp condition(%{type: type} = field, "eq", nil)
       when type in [
              :select,
              :status,
              :person,
              :file,
              :multi_select,
              :relation,
              :number,
              :datetime
            ],
       do: %{"fieldId" => field.id, "operator" => "is_empty"}

  defp condition(field, "eq", value) do
    case field.type do
      type when type in [:multi_select, :person, :file, :relation] ->
        %{"fieldId" => field.id, "operator" => "contains", "value" => option_id(field, value)}

      _ ->
        %{"fieldId" => field.id, "operator" => "equals", "value" => option_id(field, value)}
    end
  end

  defp condition(field, op, value) do
    %{
      "fieldId" => field.id,
      "operator" => Map.fetch!(@operators, op),
      "value" => option_id(field, value)
    }
  end

  defp field!(fields, name) do
    Enum.find(fields, &(&1.id == name)) || Enum.find(fields, &(&1.name == name)) ||
      refuse("No field #{inspect(name)}")
  end

  defp option_id(%{type: type, options: options}, name)
       when type in [:select, :status, :multi_select] and is_binary(name) do
    case Enum.find(options, &(&1.id == name)) || Enum.find(options, &(&1.name == name)) do
      nil -> refuse("No option #{inspect(name)}")
      option -> option.id
    end
  end

  defp option_id(%{type: :unique_id, config: config}, value) when is_binary(value) do
    prefix = Map.get(config || %{}, "prefix", "")

    if is_binary(prefix) and prefix != "" do
      String.replace_prefix(value, prefix <> "-", "")
    else
      value
    end
  end

  defp option_id(_field, value), do: value

  ## Documents

  defp read_documents(state, payload) do
    documents = documents(payload)
    rows = state.read_rows + length(documents)
    bytes = state.read_bytes + :erlang.external_size(documents)

    cond do
      rows > allowed(:read_rows) ->
        refuse(
          "Read more than #{allowed(:read_rows)} rows: read a range of an index (withIndex) and take only the rows needed"
        )

      bytes > allowed(:bytes) ->
        refuse("Read more than 16 MiB: read fewer rows, through an index (withIndex) and take")

      true ->
        {documents, %{state | read_rows: rows, read_bytes: bytes}}
    end
  end

  defp documents(payload) do
    fields = Map.new(payload.fields, &{&1.id, &1})

    boolean_defaults =
      for field <- payload.fields, field.type == :boolean, into: %{}, do: {field.name, false}

    values = Enum.group_by(payload.values, & &1.rowId)

    Enum.map(payload.rows, fn row ->
      base = Map.put(boolean_defaults, "_id", row.id)

      Enum.reduce(Map.get(values, row.id, []), base, fn value, doc ->
        case fields[value.fieldId] do
          nil -> doc
          %{type: :created_time} -> Map.put(doc, "_creationTime", millis(value.value))
          %{type: :boolean} = field -> Map.put(doc, field.name, value.value == true)
          field -> Map.put(doc, field.name, plain(field, value.value))
        end
      end)
    end)
  end

  defp millis(%DateTime{} = time), do: DateTime.to_unix(time, :millisecond)

  defp millis(time) when is_binary(time) do
    case DateTime.from_iso8601(time) do
      {:ok, time, _} -> DateTime.to_unix(time, :millisecond)
      _ -> nil
    end
  end

  defp millis(_time), do: nil

  defp plain(%{type: type, options: options}, value) when type in [:select, :status] do
    Enum.find_value(options, &(&1.id == value && &1.name))
  end

  defp plain(%{type: :multi_select, options: options}, values) when is_list(values) do
    for id <- values, option = Enum.find(options, &(&1.id == id)), do: option.name
  end

  defp plain(%{type: :number}, value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> if number == trunc(number), do: trunc(number), else: number
      _ -> value
    end
  end

  defp plain(%{type: :unique_id}, %{prefix: prefix, number: number}),
    do: format_unique_id(prefix, number)

  defp plain(%{type: :unique_id}, %{"prefix" => prefix, "number" => number}),
    do: format_unique_id(prefix, number)

  defp plain(%{type: :last_edited_time}, value), do: millis(value)
  defp plain(%{type: :rollup}, %{value: value}), do: value
  defp plain(_field, %DateTime{} = time), do: DateTime.to_iso8601(time)
  defp plain(_field, value), do: value

  defp format_unique_id(prefix, number) when is_binary(prefix) and prefix != "",
    do: "#{prefix}-#{number}"

  defp format_unique_id(_prefix, number), do: to_string(number)

  ## Cells

  defp cells(doc, fields) when is_map(doc) do
    Map.new(doc, fn {name, value} ->
      field = field!(fields, name)
      {field.id, cell(field, value)}
    end)
  end

  defp cells(_doc, _fields), do: refuse("Values are an object of fields")

  defp cell(_field, nil), do: nil
  defp cell(%{type: type}, value) when type in [:title, :text], do: to_string(value)
  defp cell(%{type: :number}, value) when is_number(value), do: to_string(value)
  defp cell(%{type: :number}, value) when is_binary(value), do: value
  defp cell(%{type: :boolean}, value), do: value == true
  defp cell(%{type: :datetime}, value) when is_integer(value), do: value

  defp cell(%{type: type} = field, value) when type in [:select, :status],
    do: option_id(field, value)

  defp cell(%{type: :multi_select} = field, value),
    do: Enum.map(list!(field, value), &option_id(field, &1))

  defp cell(%{type: :person} = field, value), do: Enum.map(list!(field, value), &to_string/1)
  defp cell(%{type: :file} = field, value), do: Enum.map(list!(field, value), &to_string/1)
  defp cell(%{type: :relation} = field, value), do: Enum.map(list!(field, value), &to_string/1)
  defp cell(field, _value), do: refuse("#{field.name} can't be written")

  defp list!(field, value) when is_list(value) and length(value) > @max_list,
    do: refuse("#{field.name} takes at most #{@max_list} values")

  defp list!(_field, value) when is_list(value), do: value
  defp list!(field, _value), do: refuse("#{field.name} takes a list")
end
