defmodule Backend.Tables.Rollups do
  @moduledoc """
  Rollups: an aggregation of a field of the rows a relation links to. They are computed when
  rows are read, for the rows read (`values/4`): nothing is copied into the rows that depend on
  a value, so no write ever rewrites every dependent row and no value is ever stale. Views
  can't sort or filter by them.
  """

  import Ecto.Query

  alias Backend.Repo
  alias Backend.Tables.{CellValue, Field, Row, RowValues}

  @numeric_aggregations ~w(sum avg median min max range)
  @date_aggregations ~w(earliest latest date_range)

  def validate_config!(_workspace_id, _table_id, _field_id, type, _config)
      when type != :rollup,
      do: :ok

  def validate_config!(_workspace_id, _table_id, _field_id, :rollup, config)
      when not is_map(config),
      do: :ok

  def validate_config!(workspace_id, table_id, _field_id, :rollup, config) do
    aggregation = config["aggregation"]
    relation_field_id = config["relationFieldId"]
    target_field_id = config["targetFieldId"]

    if relation_field_id do
      relation = field!(workspace_id, table_id, relation_field_id)

      if relation.type != :relation,
        do: raise(ArgumentError, "rollup relation field must be a relation")

      target_table_id = relation.config["targetTableId"]
      if is_nil(target_table_id), do: raise(ArgumentError, "rollup relation has no target table")

      target_field =
        if target_field_id do
          field =
            Repo.get_by!(Field, id: target_field_id, workspace_id: workspace_id, alive: true)

          if field.table_id != target_table_id do
            raise ArgumentError, "rollup target field must belong to the relation target table"
          end

          field
        end

      if not is_nil(target_field) and target_field.type == :rollup do
        raise ArgumentError, "rollups cannot target another rollup"
      end

      if not is_nil(target_field) and aggregation in @numeric_aggregations and
           target_field.type != :number do
        raise ArgumentError, "rollup aggregation #{aggregation} requires a number field"
      end

      if not is_nil(target_field) and aggregation in @date_aggregations and
           target_field.type not in [:datetime, :created_time, :last_edited_time] do
        raise ArgumentError, "rollup aggregation #{aggregation} requires a date field"
      end
    end

    :ok
  end

  @doc "Raises when `field` is the relation or target of a rollup."
  def ensure_field_not_referenced!(workspace_id, field) do
    referenced? =
      Repo.exists?(
        from rollup in Field,
          where:
            rollup.workspace_id == ^workspace_id and rollup.type == :rollup and
              rollup.alive == true and
              (fragment("?->>'relationFieldId'", rollup.config) == ^field.id or
                 fragment("?->>'targetFieldId'", rollup.config) == ^field.id)
      )

    if referenced?, do: raise(ArgumentError, "field is used by a rollup")
    :ok
  end

  ## Reading

  @doc """
  The values of the rollup `fields` of a table's `row_ids`, computed from their links, as
  `%{row_id, field_id, value_type, value}` with the value in the API's wire format.
  """
  def values(_workspace_id, _table_id, [], _row_ids), do: []
  def values(_workspace_id, _table_id, _fields, []), do: []

  def values(workspace_id, _table_id, fields, row_ids),
    do: Enum.flat_map(fields, &computed_values(workspace_id, &1, row_ids))

  defp computed_values(workspace_id, field, row_ids) do
    if configured?(field) do
      compute(workspace_id, field, row_ids)
      |> Enum.map(fn {row_id, result} ->
        %{row_id: row_id, field_id: field.id, value_type: elem(result, 0), value: wire(result)}
      end)
    else
      []
    end
  end

  defp configured?(%Field{config: %{"relationFieldId" => relation_id, "aggregation" => "count"}}),
    do: is_binary(relation_id)

  defp configured?(%Field{config: config}),
    do: is_binary(config["relationFieldId"]) and is_binary(config["targetFieldId"])

  # `[{row_id, {value_type, value}}]`, reading each row's links and their targets' values.
  defp compute(workspace_id, field, row_ids) do
    relation_field = field!(workspace_id, field.table_id, field.config["relationFieldId"])

    targets_by_row = RowValues.values_by_row(relation_field, row_ids)

    target_field_id = field.config["targetFieldId"]

    target_field =
      if target_field_id,
        do: field!(workspace_id, relation_field.config["targetTableId"], target_field_id)

    all_target_ids = targets_by_row |> Map.values() |> List.flatten() |> Enum.uniq()

    values_by_row =
      if target_field,
        do: load_values_by_row(workspace_id, target_field, all_target_ids),
        else: %{}

    Enum.map(row_ids, fn row_id ->
      target_row_ids = Map.get(targets_by_row, row_id, [])

      values =
        if target_field, do: Enum.map(target_row_ids, &Map.get(values_by_row, &1)), else: []

      {row_id, aggregate(field.config["aggregation"], target_row_ids, values, target_field)}
    end)
  end

  defp wire({_type, nil}), do: nil
  defp wire({_type, {:json, value}}), do: string_keys(value)
  defp wire({:number, value}), do: CellValue.to_wire(:number, value)
  defp wire({:datetime, value}) when is_integer(value), do: value
  defp wire({:datetime, %DateTime{} = value}), do: DateTime.to_unix(value, :millisecond)
  defp wire({_type, value}), do: value

  # As the JSON clients get, like the stored values that came back from the database.
  defp string_keys(list) when is_list(list), do: Enum.map(list, &string_keys/1)

  defp string_keys(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), string_keys(value)} end)

  defp string_keys(value), do: value

  defp aggregate("count", target_row_ids, _values, _target_field),
    do: {:number, Decimal.new(length(target_row_ids))}

  defp aggregate(aggregation, _target_row_ids, values, target_field)
       when aggregation in ["show_original", "show_unique"] do
    values = values |> Enum.reject(&empty_value?/1) |> Enum.flat_map(&flatten_value/1)

    values =
      if aggregation == "show_unique",
        do: Enum.uniq_by(values, &unique_key/1),
        else: values

    {target_field.type, {:json, Enum.map(values, &wire_value(target_field.type, &1))}}
  end

  defp aggregate(aggregation, _target_row_ids, values, _target_field)
       when aggregation in ["count_values", "count_unique"] do
    values = values |> Enum.reject(&empty_value?/1) |> Enum.flat_map(&flatten_value/1)

    count =
      if aggregation == "count_unique",
        do: values |> Enum.map(&unique_key/1) |> MapSet.new() |> MapSet.size(),
        else: length(values)

    {:number, Decimal.new(count)}
  end

  defp aggregate(aggregation, target_row_ids, values, _target_field)
       when aggregation in [
              "count_empty",
              "count_not_empty",
              "percent_empty",
              "percent_not_empty"
            ] do
    populated = Enum.count(values, &(not empty_value?(&1)))
    empty = length(target_row_ids) - populated
    count = if aggregation in ["count_empty", "percent_empty"], do: empty, else: populated

    value =
      if aggregation in ["percent_empty", "percent_not_empty"] do
        case length(target_row_ids) do
          0 -> Decimal.new(0)
          total -> Decimal.div(Decimal.new(count), Decimal.new(total))
        end
      else
        Decimal.new(count)
      end

    {:number, value}
  end

  defp aggregate(aggregation, _target_row_ids, values, _target_field)
       when aggregation in @numeric_aggregations do
    values = Enum.reject(values, &is_nil/1)

    value =
      case {aggregation, values} do
        {_, []} ->
          nil

        {"sum", values} ->
          Enum.reduce(values, Decimal.new(0), &Decimal.add/2)

        {"avg", values} ->
          values |> Enum.reduce(Decimal.new(0), &Decimal.add/2) |> Decimal.div(length(values))

        {"median", values} ->
          values = Enum.sort(values, Decimal)
          middle = div(length(values), 2)

          if rem(length(values), 2) == 1,
            do: Enum.at(values, middle),
            else:
              Decimal.div(Decimal.add(Enum.at(values, middle - 1), Enum.at(values, middle)), 2)

        {"min", values} ->
          Enum.min_by(values, & &1, Decimal)

        {"max", values} ->
          Enum.max_by(values, & &1, Decimal)

        {"range", values} ->
          Decimal.sub(Enum.max_by(values, & &1, Decimal), Enum.min_by(values, & &1, Decimal))
      end

    {:number, value}
  end

  defp aggregate(aggregation, _target_row_ids, values, _target_field)
       when aggregation in @date_aggregations do
    values = values |> Enum.reject(&is_nil/1) |> Enum.map(&datetime_ms/1)

    case {aggregation, values} do
      {_, []} ->
        {:datetime, nil}

      {"earliest", values} ->
        {:datetime, Enum.min(values)}

      {"latest", values} ->
        {:datetime, Enum.max(values)}

      {"date_range", values} ->
        {:datetime, {:json, %{"start" => Enum.min(values), "end" => Enum.max(values)}}}
    end
  end

  defp flatten_value(value) when is_list(value), do: value
  defp flatten_value(value), do: [value]

  defp empty_value?(value), do: is_nil(value) or value == "" or value == []

  defp unique_key(%Decimal{} = value), do: Decimal.normalize(value)
  defp unique_key(value), do: value

  defp wire_value(:number, value), do: CellValue.to_wire(:number, value)
  defp wire_value(:datetime, value) when is_integer(value), do: value
  defp wire_value(:datetime, %DateTime{} = value), do: DateTime.to_unix(value, :millisecond)

  defp wire_value(type, %DateTime{} = value) when type in [:created_time, :last_edited_time],
    do: DateTime.to_iso8601(value)

  defp wire_value(_type, value), do: value

  defp datetime_ms(value) when is_integer(value), do: value
  defp datetime_ms(%DateTime{} = value), do: DateTime.to_unix(value, :millisecond)

  defp load_values_by_row(workspace_id, %{type: :title}, row_ids) do
    Repo.all(from row in Row, where: row.workspace_id == ^workspace_id and row.id in ^row_ids)
    |> Map.new(&{&1.id, &1.title})
  end

  defp load_values_by_row(_workspace_id, %{type: :boolean} = field, row_ids) do
    present = RowValues.values_by_row(field, row_ids)
    Map.new(row_ids, &{&1, Map.get(present, &1, false)})
  end

  defp load_values_by_row(_workspace_id, %{type: type} = field, row_ids)
       when type in [
              :text,
              :number,
              :datetime,
              :select,
              :status,
              :multi_select,
              :person,
              :file,
              :relation
            ],
       do: RowValues.values_by_row(field, row_ids)

  defp load_values_by_row(workspace_id, %{type: type}, row_ids)
       when type in [:created_time, :created_by, :last_edited_time] do
    Repo.all(from row in Row, where: row.workspace_id == ^workspace_id and row.id in ^row_ids)
    |> Map.new(fn row ->
      value =
        case type do
          :created_time -> row.created_at
          :created_by -> row.created_by
          :last_edited_time -> row.updated_at
        end

      {row.id, value}
    end)
  end

  defp load_values_by_row(workspace_id, %{type: :unique_id} = field, row_ids) do
    prefix = field.config["prefix"] || ""

    Repo.all(
      from row in Row,
        where:
          row.workspace_id == ^workspace_id and row.table_id == ^field.table_id and
            row.id in ^row_ids,
        select: {row.id, row.number}
    )
    |> Map.new(fn {row_id, number} ->
      {row_id, %{"prefix" => prefix, "number" => Integer.to_string(number)}}
    end)
  end

  defp field!(workspace_id, table_id, field_id) do
    Repo.get_by!(Field,
      id: field_id,
      workspace_id: workspace_id,
      table_id: table_id,
      alive: true
    )
  end
end
