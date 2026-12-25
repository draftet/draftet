defmodule Backend.Tables.CellConflicts do
  @moduledoc """
  Edits of cells that changed since their author saw them.

  A client sends the value the person saw when they started editing with the new one (`"base"`
  of `setTableCell`). If the cell holds something else by the time the edit arrives, writing it
  would silently replace someone's newer value. The cell keeps its value then, and the edit is
  stored here for its author to compare and choose. It isn't part of the cell: queries,
  rollups and app functions only see the cell's value.

  Lists (options, people, files) are merged instead: what the edit added and removed is applied to
  the list there now.

  Writes without a base (app functions, imports, the API) set the cell as they always did.
  """

  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.{Repo, Tables}
  alias Backend.Tables.{CellConflict, CellValue, Field, FieldOption, RowValues}

  @list_types [:multi_select, :person, :file]
  @rows_per_query 200

  @doc """
  What the `setTableCell` arguments say about the value the edit was made on, by cell:
  `%{{row_id, field_id} => args}`. Of several edits of a cell the first counts: the later ones
  were made on it.
  """
  def bases(args) do
    args
    |> Enum.reverse()
    |> Map.new(&{{&1["rowId"], &1["fieldId"]}, &1})
    |> Map.filter(fn {_cell, args} -> Map.has_key?(args, "base") end)
  end

  @doc """
  The cells to write of `cells` (`{row_id, field, normalized value}`), whose rows the caller has
  locked: those that conflict are stored as conflicts of `user_id` and left out, lists are
  merged. `titles` holds the rows' titles.
  """
  def settle!(_workspace_id, _user_id, _table_id, cells, bases, _titles) when bases == %{},
    do: cells

  def settle!(workspace_id, user_id, table_id, cells, bases, titles) do
    current = current_values(cells, bases, titles)

    Enum.flat_map(cells, fn {row_id, field, value} = cell ->
      case Map.fetch(bases, {row_id, field.id}) do
        {:ok, args} ->
          conflict_id = args["conflictId"]

          case decide(field, args["base"], value, current[{row_id, field.id}]) do
            {:write, value} ->
              written = CellValue.to_wire(field.type, value)
              delete_resolved!(user_id, row_id, field, conflict_id, written)
              [{row_id, field, value}]

            :same ->
              written = CellValue.to_wire(field.type, current[{row_id, field.id}])
              delete_resolved!(user_id, row_id, field, conflict_id, written)
              []

            :conflict ->
              store!(workspace_id, user_id, table_id, row_id, field, args["base"], value)
              []
          end

        :error ->
          [cell]
      end
    end)
  end

  @doc false
  def decide(%Field{} = field, base, value, current) do
    base =
      case CellValue.normalize(field.type, base, field.config) do
        {:ok, base} -> {:ok, base}
        # A cell that never had a value.
        {:error, _} when base in [nil, []] -> {:ok, nil}
        # E.g. of the type the field had before.
        {:error, _} -> :unknown
      end

    cond do
      same?(field.type, current, value) -> :same
      base != :unknown and same?(field.type, current, elem(base, 1)) -> {:write, value}
      field.type in @list_types -> merge(field, base, value || [], current || [])
      true -> :conflict
    end
  end

  defp merge(field, base, value, current) do
    base = if base == :unknown, do: [], else: elem(base, 1) || []
    merged = Enum.uniq((current -- (base -- value)) ++ (value -- base))

    cond do
      field.config["cardinality"] == "one" and length(merged) > 1 -> :conflict
      merged == current -> :same
      match?({:error, _}, CellValue.normalize(field.type, merged, field.config)) -> :conflict
      true -> {:write, merged}
    end
  end

  defp same?(:number, %Decimal{} = a, %Decimal{} = b), do: Decimal.equal?(a, b)
  defp same?(:boolean, a, b), do: (a || false) == (b || false)
  defp same?(_type, a, b), do: blank(a) == blank(b)

  defp blank(value) when value in ["", []], do: nil
  defp blank(value), do: value

  defp current_values(cells, bases, titles) do
    cells
    |> Enum.filter(fn {row_id, field, _} -> Map.has_key?(bases, {row_id, field.id}) end)
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.flat_map(fn
      {%Field{type: :title, id: id}, row_ids} ->
        Enum.map(row_ids, &{{&1, id}, titles[&1]})

      {field, row_ids} ->
        for {row_id, value} <- RowValues.values_by_row(field, row_ids),
            do: {{row_id, field.id}, value}
    end)
    |> Map.new()
  end

  # An edit made on a conflicting one, or sent again, takes its place: one person's successive
  # edits of a cell leave their last value, not each on the way.
  defp store!(workspace_id, user_id, table_id, row_id, field, base, value) do
    value = CellValue.to_wire(field.type, value)

    earlier =
      from(c in CellConflict,
        where: c.user_id == ^user_id and c.row_id == ^row_id and c.field_id == ^field.id,
        order_by: [desc: c.updated_at],
        lock: "FOR UPDATE"
      )
      |> Repo.all()
      |> Enum.find(fn earlier ->
        Enum.any?([base, value], &same_wire?(field.type, earlier.value["value"], &1))
      end)

    cond do
      is_nil(earlier) ->
        Repo.insert!(%CellConflict{
          workspace_id: workspace_id,
          user_id: user_id,
          table_id: table_id,
          row_id: row_id,
          field_id: field.id,
          field_type: to_string(field.type),
          value: %{"value" => value},
          base: %{"value" => base}
        })

      # Back to what they started from: nothing of theirs is left to choose.
      same_wire?(field.type, earlier.base["value"], value) ->
        Repo.delete!(earlier)

      true ->
        earlier
        |> Ecto.Changeset.change(value: %{"value" => value})
        |> Repo.update!()
    end
  end

  # The conflict the edit says it resolves, and those whose value the cell has now.
  defp delete_resolved!(user_id, row_id, field, conflict_id, written) do
    resolved =
      from(c in CellConflict,
        where: c.user_id == ^user_id and c.row_id == ^row_id and c.field_id == ^field.id
      )
      |> Repo.all()
      |> Enum.filter(
        &(&1.id == conflict_id or same_wire?(field.type, &1.value["value"], written))
      )
      |> Enum.map(& &1.id)

    if resolved != [], do: Repo.delete_all(from c in CellConflict, where: c.id in ^resolved)
    :ok
  end

  # Values as clients send them: numbers are strings, written in different ways.
  defp same_wire?(type, a, b) when type in [:number, "number"] do
    case {decimal(a), decimal(b)} do
      {%Decimal{} = a, %Decimal{} = b} -> Decimal.equal?(a, b)
      _ -> blank(a) == blank(b)
    end
  end

  defp same_wire?(type, a, b) when type in [:boolean, "boolean"],
    do: (a || false) == (b || false)

  defp same_wire?(_type, a, b), do: blank(a) == blank(b)

  defp decimal(value) when is_binary(value) do
    case Decimal.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp decimal(value) when is_integer(value), do: Decimal.new(value)
  defp decimal(value) when is_float(value), do: Decimal.from_float(value)
  defp decimal(_value), do: nil

  @doc """
  The cells where edits among `operations` left conflicts of `user_id`, also when they were sent
  (and stored) before and only the answer was lost.
  """
  def conflicted(user_id, operations) do
    # The last edit of a cell is the one stored; an older conflict of it holds another value.
    values =
      for %{"command" => "setTableCell", "args" => %{"base" => _} = args} <- operations,
          into: %{},
          do: {{args["rowId"], args["fieldId"]}, args["value"]}

    row_ids = values |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    if row_ids == [] do
      []
    else
      Repo.all(from c in CellConflict, where: c.user_id == ^user_id and c.row_id in ^row_ids)
      |> Enum.filter(fn conflict ->
        case Map.fetch(values, {conflict.row_id, conflict.field_id}) do
          {:ok, value} -> same_wire?(conflict.field_type, conflict.value["value"], value)
          :error -> false
        end
      end)
      |> Enum.map(&%{rowId: &1.row_id, fieldId: &1.field_id})
      |> Enum.uniq()
    end
  end

  @doc """
  The user's conflicts in a workspace, newest first. Where the user can still see the cell they
  come with its names and value now (`available`); otherwise with nothing but what the user
  entered.
  """
  def list(user, workspace_id) do
    conflicts =
      Repo.all(
        from c in CellConflict,
          where: c.user_id == ^user.id and c.workspace_id == ^workspace_id,
          order_by: [desc: c.inserted_at, desc: c.id]
      )

    cells =
      conflicts
      |> Enum.group_by(& &1.table_id)
      |> Enum.reduce(%{}, fn {table_id, conflicts}, cells ->
        Map.merge(cells, cells(user, workspace_id, table_id, conflicts))
      end)

    Enum.map(conflicts, fn conflict ->
      Map.merge(
        %{
          id: conflict.id,
          tableId: conflict.table_id,
          rowId: conflict.row_id,
          fieldId: conflict.field_id,
          fieldType: conflict.field_type,
          value: conflict.value["value"],
          createdAt: conflict.inserted_at,
          available: false
        },
        Map.get(cells, {conflict.row_id, conflict.field_id}, %{})
      )
    end)
  end

  @doc "Drops a conflict of the user: the cell's value stays."
  def dismiss(user, id) do
    Repo.delete_all(from c in CellConflict, where: c.id == ^id and c.user_id == ^user.id)
    :ok
  end

  defp cells(user, workspace_id, table_id, conflicts) do
    table =
      Repo.one(
        from b in Block,
          where:
            b.id == ^table_id and b.workspace_id == ^workspace_id and b.type == :table and
              b.alive == true
      )

    if table, do: visible_cells(user, table, conflicts), else: %{}
  end

  defp visible_cells(user, table, conflicts) do
    field_ids = conflicts |> Enum.map(& &1.field_id) |> Enum.uniq()

    fields =
      Repo.all(
        from f in Field,
          where: f.table_id == ^table.id and f.id in ^field_ids and f.alive == true
      )

    options =
      Repo.all(
        from o in FieldOption,
          where: o.table_id == ^table.id and o.field_id in ^field_ids and o.alive == true,
          select: {o.field_id, %{id: o.id, name: o.name}}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    conflicts
    |> Enum.map(& &1.row_id)
    |> Enum.uniq()
    |> Enum.chunk_every(@rows_per_query)
    |> Enum.flat_map(fn row_ids ->
      params = %{"rowIds" => row_ids, "limit" => length(row_ids)}

      case Tables.query_rows_for_user(table, params, user) do
        {:ok, payload} ->
          values = Map.new(payload.values, &{{&1.rowId, &1.fieldId}, &1.value})
          title_ids = for v <- payload.values, v.type in [:title, "title"], do: {v.rowId, v.value}
          titles = Map.new(title_ids)

          for row <- payload.rows, field <- fields do
            {{row.id, field.id},
             %{
               available: true,
               current: values[{row.id, field.id}],
               fieldType: field.type,
               fieldName: field.name,
               tableName: table.text,
               rowTitle: titles[row.id] || "",
               options: Map.get(options, field.id, [])
             }}
          end

        :forbidden ->
          []
      end
    end)
    |> Map.new()
  end
end
