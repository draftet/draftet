defmodule Backend.Tables.RowIndexes do
  @moduledoc """
  Indexes of a table, as in Convex: an ordered list of fields, each ascending or descending,
  optionally ending with the table's manual order. An index over "Status, Due date" keeps
  every row of the table sorted by its status, then its due date, then its id.

  A query uses an index when its conditions give one value for each of the index's first
  fields ("Status is To do") and its sort is the rest of the list ("Due date, ascending"), or,
  without a sort, the rest is the manual order. Conditions on the first field after the
  matched ones that bound it ("Due before 1 December") narrow the part read. Every other
  condition (`or`, "is not", a field the index doesn't hold) is checked row by row while the
  rows are read in the index's order, so a page reads its rows plus those the conditions skip.

  An index sorted one way also serves the opposite sort of its one sorted field ("Due date,
  descending" from "Status, Due date"), read backwards.

  Fields matched by a value: checkbox, select, status, person, multi-select, created by, title,
  text and numbers; all of them but text, titles and creators also by "is empty". "Is not
  empty" bounds a sorted number, date or time. Fields sorted by: numbers, dates, created and edited times, checkboxes,
  titles, texts (in the order text sorts everywhere, `en-x-icu`), selects and statuses (by
  option order) and created by. Only numbers, dates, times and checkboxes can be descending
  inside an index. Person and multi-select fields give a row one entry per value; an index has
  at most one of them. Texts count by their first 200 characters, and an index has at most two.

  Each live row has one entry (`table_row_index_entries`) per index, whose key holds its
  values in the index's order (`table_row_index_keys`); triggers on `table_rows` and
  `table_field_options` keep entries in step with every write.
  """

  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.Repo
  alias Backend.Tables.{Field, RowQuery}

  @matched_types [
    :boolean,
    :select,
    :status,
    :person,
    :file,
    :multi_select,
    :relation,
    :created_by,
    :number,
    :unique_id,
    :datetime,
    :created_time,
    :last_edited_time,
    :title,
    :text
  ]
  @sorted_types [
    :number,
    :unique_id,
    :datetime,
    :created_time,
    :last_edited_time,
    :boolean,
    :title,
    :text,
    :select,
    :status,
    :created_by
  ]
  # Kinds whose key element can be inverted, so they can be descending inside an index.
  @invertible_types [:number, :unique_id, :datetime, :created_time, :last_edited_time, :boolean]
  @text_types [:title, :text]
  @multi_value_types [:person, :file, :multi_select, :relation]
  # Matched by a key element that other values can share (an option's rank, a text's first
  # 200 characters): the condition is also checked row by row.
  @rechecked_types [:select, :status, :title, :text]
  # Matched by "is empty".
  @emptied_types [:select, :status, :person, :file, :multi_select, :relation, :number, :datetime]
  @max_fields 6
  @max_indexes 32
  @build_batch 2_000
  @max_text_fields 2
  @collation ~s{COLLATE "en-x-icu"}

  ## Declaring

  @doc """
  Creates an index named `name` over `spec` and fills it (`create!/4`, then `build!/1`).
  `spec` lists fields in order: a field id (ascending) or `{field_id, :desc}`.
  """
  def declare!(workspace_id, table_id, name, spec) do
    index = create!(workspace_id, table_id, name, spec)
    build!(index.id)
    get(table_id, name)
  end

  @doc """
  Creates an index named `name` over `spec` and fills it in the background: a
  `Backend.Workflows.BuildRowIndex` run, inserted with it, so it resumes after a restart.
  Queries use it once it is built. Without background work (tests), it is filled at once.
  """
  def start!(workspace_id, table_id, name, spec) do
    if Application.get_env(:backend, :endurant_enabled, true) do
      {:ok, %{index: index}} =
        Ecto.Multi.new()
        |> Ecto.Multi.run(:index, fn _repo, _changes ->
          {:ok, insert!(workspace_id, table_id, name, spec)}
        end)
        |> Endurant.insert(:build, Backend.Workflows.BuildRowIndex, fn %{index: id} ->
          %{"index_id" => id}
        end)
        |> Repo.transaction(timeout: :infinity)

      Enum.find(list(table_id), &(&1.id == index))
    else
      declare!(workspace_id, table_id, name, spec)
    end
  end

  @doc """
  Creates an index named `name` over `spec`, not yet built: from now on writes keep the
  entries of the rows they change, and `build!/1` adds those of the others. A table has at
  most #{@max_indexes} indexes, each a different list of fields.
  """
  def create!(workspace_id, table_id, name, spec) do
    {:ok, id} = Repo.transaction(fn -> insert!(workspace_id, table_id, name, spec) end)
    Enum.find(list(table_id), &(&1.id == id))
  end

  # Writes that began before the table's lock are committed when it is taken, so the build
  # reads them; those after it see the index.
  defp insert!(workspace_id, table_id, name, spec) do
    id = Ecto.UUID.generate()

    if lock_table!(table_id) != workspace_id,
      do: raise(ArgumentError, "the table is not in this workspace")

    entries = parse_spec!(spec)
    fields = fields!(table_id, Enum.map(entries, &elem(&1, 0)))
    descending = Enum.map(entries, &elem(&1, 1))
    validate!(name, fields, descending)
    existing = list(table_id)

    if Enum.any?(
         existing,
         &(&1.field_ids == Enum.map(fields, fn field -> field.id end) and
             &1.descending == descending)
       ),
       do: raise(ArgumentError, "the table has this index")

    if length(existing) >= @max_indexes,
      do: raise(ArgumentError, "a table has at most #{@max_indexes} indexes")

    query!(
      """
      INSERT INTO table_row_indexes
        (id, workspace_id, table_id, name, field_ids, descending, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, now(), now())
      """,
      [
        uuid(id),
        uuid(workspace_id),
        uuid(table_id),
        name,
        Enum.map(fields, &uuid(&1.id)),
        descending
      ]
    )

    id
  end

  @doc """
  Fills an index created by `create!/4` from the table's rows, a batch of rows at a time in
  their manual order, then marks it built. A batch locks its rows (`FOR SHARE`), as it locks
  the options its select and status fields sort by: a write to one of them waits, or is
  committed before the batch reads it. Rows written since the index was created already have
  their entries, which the batch computes the same. Returns `:dropped` if the index is
  dropped meanwhile.
  """
  def build!(index_id) do
    build_from(index_id, nil)
  end

  defp build_from(index_id, cursor) do
    case build_batch(index_id, cursor) do
      :dropped ->
        :dropped

      :done ->
        query!("UPDATE table_row_indexes SET built = true, updated_at = now() WHERE id = $1", [
          uuid(index_id)
        ])

        :ok

      {:more, cursor} ->
        build_from(index_id, cursor)
    end
  end

  defp build_batch(index_id, cursor) do
    {:ok, result} =
      Repo.transaction(
        fn ->
          case query!(
                 """
                 SELECT workspace_id, table_id FROM table_row_indexes WHERE id = $1 FOR KEY SHARE
                 """,
                 [uuid(index_id)]
               ).rows do
            [] -> :dropped
            [[workspace_id, table_id]] -> fill_batch(index_id, workspace_id, table_id, cursor)
          end
        end,
        timeout: :infinity
      )

    result
  end

  defp fill_batch(index_id, workspace_id, table_id, cursor) do
    query!(
      """
      SELECT 1 FROM table_field_options AS option
      JOIN table_row_indexes AS row_index ON option.field_id = ANY(row_index.field_ids)
      WHERE row_index.id = $1
      ORDER BY option.id
      FOR SHARE OF option
      """,
      [uuid(index_id)]
    )

    {after_cursor, params} =
      case cursor do
        nil -> {"", []}
        {rank, id} -> {"AND (rank, id) > ($4, $5)", [rank, id]}
      end

    rows =
      query!(
        """
        SELECT id, rank FROM table_rows
        WHERE workspace_id = $1 AND table_id = $2 AND alive #{after_cursor}
        ORDER BY rank, id
        LIMIT $3
        FOR SHARE
        """,
        [workspace_id, table_id, @build_batch | params]
      ).rows

    case rows do
      [] ->
        :done

      rows ->
        # A new statement, so it reads the rows as they are once locked.
        query!(
          """
          INSERT INTO table_row_index_entries (index_id, value_key, row_id)
          SELECT kinds.id, key, row.id
          FROM table_row_index_kinds AS kinds
          JOIN table_rows AS row ON row.id = ANY($2),
          table_row_index_keys(kinds.kinds, kinds.field_ids, kinds.descending, row.cell_values,
            table_row_index_row_fields(row.title, row.created_at, row.updated_at, row.created_by, row.number),
            row.rank) AS key
          WHERE kinds.id = $1 AND row.table_id = kinds.table_id AND row.alive
          ON CONFLICT DO NOTHING
          """,
          [uuid(index_id), Enum.map(rows, &hd/1)]
        )

        [last_id, last_rank] = List.last(rows)
        {:more, {last_rank, last_id}}
    end
  end

  defp parse_spec!(spec) when is_list(spec) do
    Enum.map(spec, fn
      id when is_binary(id) -> {id, false}
      {id, :asc} when is_binary(id) -> {id, false}
      {id, :desc} when is_binary(id) -> {id, true}
      _ -> raise ArgumentError, "an index lists fields"
    end)
  end

  defp parse_spec!(_spec), do: raise(ArgumentError, "an index lists fields")

  @doc "Removes an index."
  def drop!(table_id, name) do
    {:ok, _} =
      Repo.transaction(
        fn ->
          lock_table!(table_id)

          query!("DELETE FROM table_row_indexes WHERE table_id = $1 AND name = $2", [
            uuid(table_id),
            name
          ])
        end,
        timeout: :infinity
      )

    :ok
  end

  @doc "Removes the indexes over any of `field_ids`, before they are deleted or change type."
  def drop_with_fields!(table_id, field_ids) do
    for index <- list(table_id),
        Enum.any?(index.field_ids, &(&1 in field_ids)),
        do: drop!(table_id, index.name)

    :ok
  end

  @doc """
  The indexes of a table, as `%{id, name, field_ids, kinds, descending, built}`: one not
  `built` is still being filled (`build!/1`), and no query uses it.
  """
  def list(table_id) do
    Backend.Tables.ReadCache.fetch({:row_indexes, table_id}, fn -> load(table_id) end)
  end

  defp load(table_id) do
    query!(
      """
      SELECT row_index.id::text, row_index.name, kinds.field_ids::text[], kinds.kinds,
        row_index.descending, row_index.built
      FROM table_row_indexes AS row_index
      JOIN table_row_index_kinds AS kinds ON kinds.id = row_index.id
      WHERE row_index.table_id = $1
      ORDER BY row_index.name
      """,
      [uuid(table_id)]
    ).rows
    |> Enum.map(fn [id, name, field_ids, kinds, descending, built] ->
      %{
        id: id,
        name: name,
        field_ids: field_ids,
        kinds: Enum.map(kinds, &String.to_existing_atom/1),
        descending: descending,
        built: built
      }
    end)
  end

  @doc "The index of a table named `name`, or `nil`."
  def get(table_id, name), do: Enum.find(list(table_id), &(&1.name == name))

  @doc "An index as `declare!/4` takes it."
  def spec(index) do
    Enum.zip_with(index.field_ids, index.descending, fn
      id, true -> {id, :desc}
      id, false -> id
    end)
  end

  @doc """
  A spec (`declare!/4`) as JSON: `%{fields: [%{fieldId, direction}]}`.
  """
  def public_spec(spec) do
    %{
      fields:
        Enum.map(spec, fn
          {id, :desc} -> %{fieldId: id, direction: "desc"}
          id -> %{fieldId: id, direction: "asc"}
        end)
    }
  end

  @doc "A spec from its JSON (`public_spec/1`)."
  def parse_public_spec!(%{"fields" => fields}) when is_list(fields) do
    Enum.map(fields, fn
      %{"fieldId" => id, "direction" => "desc"} when is_binary(id) -> {id, :desc}
      %{"fieldId" => id} when is_binary(id) -> id
      _ -> raise ArgumentError, "invalid index field"
    end)
  end

  def parse_public_spec!(_spec), do: raise(ArgumentError, "an index lists fields")

  defp fields!(table_id, field_ids) do
    found =
      Repo.all(
        from field in Field,
          where: field.table_id == ^table_id and field.id in ^field_ids and field.alive == true
      )
      |> Map.new(&{&1.id, &1})

    Enum.map(field_ids, fn id ->
      Map.get(found, id) || raise(ArgumentError, "unknown field #{id}")
    end)
  end

  defp validate!(name, fields, descending) do
    if not is_binary(name) or String.trim(name) == "",
      do: raise(ArgumentError, "an index needs a name")

    if fields == [] or length(fields) > @max_fields,
      do: raise(ArgumentError, "an index has 1 to #{@max_fields} fields")

    if length(Enum.uniq_by(fields, & &1.id)) != length(fields),
      do: raise(ArgumentError, "index fields must be unique")

    if Enum.any?(fields, &(&1.type not in (@matched_types ++ @sorted_types))),
      do:
        raise(
          ArgumentError,
          "an index can hold title, text, number, unique ID, checkbox, select, status, person, multi-select, relation, date, created by, created time and edited time fields"
        )

    if Enum.any?(Enum.zip(fields, descending), fn {field, desc} ->
         desc and field.type not in @invertible_types
       end),
       do:
         raise(
           ArgumentError,
           "only numbers, unique IDs, dates, times and checkboxes can be descending in an index; others are read backwards"
         )

    if Enum.count(fields, &(&1.type in @text_types)) > @max_text_fields,
      do: raise(ArgumentError, "an index can have #{@max_text_fields} text fields")

    if Enum.count(fields, &(&1.type in @multi_value_types)) > 1,
      do: raise(ArgumentError, "an index can have one person, multi-select or relation field")

    :ok
  end

  # The lock field changes take (`Backend.Tables`); the triggers lock the table's block
  # `FOR KEY SHARE`, so writes wait while an index is created or dropped.
  # Returns the table's workspace id.
  defp lock_table!(table_id) do
    Repo.one!(
      from block in Block,
        where: block.id == ^table_id and block.type == :table,
        lock: "FOR UPDATE",
        select: block.workspace_id
    )
  end

  ## Planning

  @doc """
  How an index serves a normalized `Backend.Tables.RowQuery` query: `{:ok, plan}` with the
  index that matches the most of its conditions, otherwise `:none`. The plan's `residual` is
  the filter checked row by row (`nil` when the index covers every condition).
  """
  def plan(table_id, normalized) do
    if unplanned?(normalized) do
      :none
    else
      conditions = conjuncts(normalized.filter)
      security = Map.get(normalized, :security_filter)

      table_id
      |> list()
      |> Enum.filter(& &1.built)
      |> Enum.flat_map(fn index ->
        case match(index, normalized.order_by, conditions) do
          {:ok, plan} -> [with_security(plan, security)]
          :none -> []
        end
      end)
      |> Enum.min_by(&{-length(&1.equal), &1.residual_count}, fn -> nil end)
      |> case do
        nil -> :none
        plan -> {:ok, plan}
      end
    end
  end

  defp unplanned?(normalized),
    do: normalized.row_ids != nil or Map.get(normalized, :use_view_positions, false)

  # Rows read through a view that restricts access are checked against all of its filter,
  # the conditions the index covers included, in the statement that reads them.
  defp with_security(plan, nil), do: plan

  defp with_security(%{residual: nil} = plan, security), do: %{plan | residual: security}

  defp with_security(plan, security),
    do: %{plan | residual: %{group: "and", conditions: [plan.residual, security]}}

  # The conditions a filter ANDs, nested AND groups flattened; an OR group is one condition.
  defp conjuncts(nil), do: []

  defp conjuncts(%{group: "and", conditions: conditions}),
    do: Enum.flat_map(conditions, &conjuncts/1)

  defp conjuncts(condition), do: [condition]

  defp match(index, order_by, conditions) do
    fields = Enum.zip([index.field_ids, index.kinds, index.descending])
    {equal, rest, conditions, recheck} = equalities(fields, conditions)

    with {:ok, reverse} <- order_fits(index, rest, order_by),
         {lower_upper, conditions} <- bounds(rest, order_by, conditions) do
      {:ok,
       %{
         index_id: index.id,
         equal: equal,
         rest: rest,
         reverse: reverse,
         bounds: lower_upper,
         residual: residual(conditions ++ recheck),
         residual_count: length(conditions),
         left: conditions
       }}
    else
      _ -> :none
    end
  end

  # One condition giving a value for each of the index's first fields, as
  # `{kind, JSON value, descending}`; the fields after them, the conditions left, and those
  # matched that are also checked row by row.
  defp equalities(fields, conditions) do
    Enum.reduce_while(fields, {[], fields, conditions, []}, fn {field_id, kind, desc},
                                                               {equal, rest, left, recheck} ->
      case Enum.find_index(left, &equality?(&1, field_id, kind)) do
        nil ->
          {:halt, {equal, rest, left, recheck}}

        index ->
          {condition, left} = List.pop_at(left, index)

          recheck =
            if kind in @rechecked_types or condition.operator == "is_empty",
              do: recheck ++ [condition],
              else: recheck

          equal = equal ++ [{kind, Jason.encode!(condition.value), desc}]
          {:cont, {equal, tl(rest), left, recheck}}
      end
    end)
  end

  # "Is empty" is the missing value, which a key holds as `NULL`: also for an empty list or an
  # option that no longer exists, which the condition, checked again, drops.
  defp equality?(%{field: %Field{id: id}, operator: "is_empty"}, id, kind),
    do: kind in @emptied_types

  defp equality?(%{field: %Field{id: id}, operator: operator, value: value}, id, kind)
       when not is_nil(value) do
    case {kind, operator} do
      {kind, "equals"}
      when kind in [
             :boolean,
             :select,
             :status,
             :created_by,
             :datetime,
             :created_time,
             :last_edited_time
           ] ->
        true

      {kind, "equals"} when kind in @text_types ->
        is_binary(value)

      {kind, "equals"} when kind in [:number, :unique_id] ->
        exact?(kind, value)

      {kind, "contains"} when kind in @multi_value_types ->
        true

      _ ->
        false
    end
  end

  defp equality?(_condition, _id, _kind), do: false

  # The query's order is the rest of the index (`{:ok, false}`), or its one sorted field the
  # other way round (`{:ok, true}`: read backwards). Ties are in the manual order, with which
  # every index ends: without a sort, every field is matched.
  defp order_fits(_index, [], []), do: {:ok, false}
  defp order_fits(_index, _rest, []), do: :none

  defp order_fits(_index, rest, order_by) do
    fits = fn flip ->
      length(rest) == length(order_by) and
        Enum.all?(Enum.zip(rest, order_by), fn {{field_id, kind, desc}, order} ->
          order.field.id == field_id and kind in @sorted_types and order.nulls == "last" and
            desc != flip == (order.direction == "desc")
        end)
    end

    cond do
      fits.(false) -> {:ok, false}
      length(rest) == 1 and fits.(true) -> {:ok, true}
      true -> :none
    end
  end

  # Bounds on the first sorted field, as `{operator, value}` (none for values only); the
  # conditions left.
  defp bounds([{field_id, kind, desc} | _rest], [_ | _], conditions)
       when kind in [:number, :unique_id, :datetime, :created_time, :last_edited_time] do
    {bounds, left} =
      Enum.flat_map_reduce(conditions, [], fn condition, left ->
        case bound(condition, field_id, kind) do
          {:ok, bounds} -> {[bounds], left}
          :none -> {[], left ++ [condition]}
        end
      end)

    # "Is not empty" bounds the values with none of its own: they all sort before the missing.
    if bounds == [],
      do: {nil, left},
      else: {%{kind: kind, descending: desc, bounds: Enum.concat(bounds)}, left}
  end

  defp bounds(_rest, _order_by, conditions), do: {nil, conditions}

  defp bound(%{field: %{id: id}, operator: "is_not_empty"}, id, _kind), do: {:ok, []}

  defp bound(%{field: %{id: id}, operator: operator, value: value}, id, kind) do
    values = if operator == "between", do: List.wrap(value), else: [value]

    cond do
      not Enum.all?(values, &(not is_nil(&1) and exact?(kind, &1))) ->
        :none

      operator == "between" ->
        [lower, upper] = values
        {:ok, [{">=", lower}, {"<=", upper}]}

      operator in ["greater_than", "greater_than_or_equal", "less_than", "less_than_or_equal"] ->
        {:ok, [{sql_operator(operator), value}]}

      true ->
        :none
    end
  end

  defp bound(_condition, _id, _kind), do: :none

  defp sql_operator("greater_than"), do: ">"
  defp sql_operator("greater_than_or_equal"), do: ">="
  defp sql_operator("less_than"), do: "<"
  defp sql_operator("less_than_or_equal"), do: "<="

  defp residual([]), do: nil
  defp residual([condition]), do: condition
  defp residual(conditions), do: %{group: "and", conditions: conditions}

  # Numbers within the limits of cells (`Backend.Tables.CellValue`): at most 20 integer and
  # 18 decimal digits. Filters accept any decimal, which the key would round.
  defp exact?(:number, value) do
    case value |> to_string() |> Decimal.new() |> Decimal.normalize() do
      %Decimal{coef: coef, exp: exp} when is_integer(coef) ->
        exp >= -18 and length(Integer.digits(coef)) + exp <= 20

      _infinite_or_nan ->
        false
    end
  rescue
    _ -> false
  end

  defp exact?(:unique_id, value) do
    case value |> to_string() |> Integer.parse() do
      {number, ""}
      when number >= -9_223_372_036_854_775_808 and number <= 9_223_372_036_854_775_807 ->
        true

      _ ->
        false
    end
  end

  defp exact?(_kind, _value), do: true

  @doc """
  The index that would serve a normalized query (`declare!/4`'s spec): `{:ok, spec}`, or
  `{:error, why}` when no index can. Its fields are those the conditions give one value, then
  the sort, or the manual order without one; other conditions are checked row by row.
  """
  def suggest(normalized) do
    conditions = conjuncts(normalized.filter)

    matched =
      conditions
      |> Enum.filter(fn
        %{field: %Field{type: type} = field} = condition ->
          equality?(condition, field.id, type)

        _ ->
          false
      end)
      |> Enum.map(& &1.field)
      |> Enum.uniq_by(& &1.id)
      |> Enum.reject(&(&1.id in Enum.map(normalized.order_by, fn order -> order.field.id end)))
      |> one_multi_value()

    cond do
      Enum.any?(normalized.order_by, &(&1.field.type not in @sorted_types)) ->
        {:error, "an index can't sort by this field"}

      Enum.count(matched ++ Enum.map(normalized.order_by, & &1.field), &(&1.type in @text_types)) >
          @max_text_fields ->
        {:error, "an index has at most #{@max_text_fields} text fields"}

      # One sort that can't be inverted: ascending in the index, read backwards.
      match?(
        [%{direction: "desc", field: %Field{type: type}}] when type not in @invertible_types,
        normalized.order_by
      ) ->
        [%{field: field}] = normalized.order_by
        {:ok, Enum.map(matched, & &1.id) ++ [field.id]}

      Enum.any?(
        normalized.order_by,
        &(&1.direction == "desc" and &1.field.type not in @invertible_types)
      ) ->
        {:error,
         "an index sorts text, selects and statuses descending only as its one sorted field"}

      Enum.any?(normalized.order_by, &(&1.nulls != "last")) ->
        {:error, "an index keeps empty values last"}

      matched == [] and normalized.order_by == [] ->
        {:error, "no condition an index can match"}

      length(matched) + length(normalized.order_by) > @max_fields ->
        {:error, "an index has at most #{@max_fields} fields"}

      normalized.order_by == [] ->
        {:ok, Enum.map(matched, & &1.id)}

      true ->
        {:ok,
         Enum.map(matched, & &1.id) ++
           Enum.map(normalized.order_by, fn
             %{direction: "desc", field: field} -> {field.id, :desc}
             %{field: field} -> field.id
           end)}
    end
  end

  @doc """
  How a normalized query is read, for a table's editors. `level` is `"full"` when an index
  covers every condition and the order, so a page reads only its rows (or, without a
  filter, the order alone does: `indexId` `nil`); `"partial"` when an index gives the order
  but leaves conditions to check on each row; and `"none"`. `indexes` lists every index of
  the table, whether it is `building`, with each of its fields `used` by the query or not
  (a building index's once it is built); `suggestion` the index that would make it full
  (`public_spec/1`), if one would and the table doesn't have it.
  """
  def status(table_id, normalized) do
    conditions = conjuncts(normalized.filter)
    indexes = list(table_id)

    {level, used, unindexed} =
      cond do
        order_alone?(normalized) ->
          {"full", nil, {[], []}}

        match?({:ok, _plan}, plan(table_id, normalized)) ->
          {:ok, plan} = plan(table_id, normalized)
          level = if(plan.residual_count == 0, do: "full", else: "partial")
          {level, plan.index_id, {plan.left, []}}

        true ->
          {"none", nil, {conditions, normalized.order_by}}
      end

    {left, order} = unindexed

    %{
      level: level,
      indexId: used,
      # What is read without an index: conditions checked on each row, and the order all of
      # the rows are sorted in.
      unindexed: %{
        conditions: Enum.map(left, &RowQuery.public_filter/1),
        orderBy: Enum.map(order, &RowQuery.public_order/1)
      },
      suggestion: if(level != "full", do: suggestion(normalized, conditions, indexes)),
      indexes:
        for index <- indexes do
          %{
            id: index.id,
            used: index.id == used,
            building: not index.built,
            fields: used_fields(index, normalized, conditions)
          }
        end
    }
  end

  # The index's fields, all `used` when the index serves the query's order (its first fields
  # given one value each), none otherwise.
  defp used_fields(index, normalized, conditions) do
    used =
      not unplanned?(normalized) and
        match?({:ok, _plan}, match(index, normalized.order_by, conditions))

    Enum.zip_with(index.field_ids, index.descending, fn id, desc ->
      %{fieldId: id, direction: if(desc, do: "desc", else: "asc"), used: used}
    end)
  end

  @doc """
  Whether a query without a filter is read in an order the table keeps without an index: the
  manual order, creation time (as Convex's `by_creation_time`) or one number field's.
  """
  def order_alone?(normalized) do
    is_nil(normalized.filter) and
      (normalized.order_by == [] or unplanned?(normalized) or
         match?(
           [%{field: %Field{type: type}}] when type in [:number, :created_time],
           normalized.order_by
         ))
  end

  # The index `suggest/1` gives, if it would cover every condition and the order, can be
  # created (`validate!/3`) and the table doesn't have it.
  defp suggestion(normalized, conditions, indexes) do
    fields =
      Map.new(
        Enum.flat_map(conditions, &List.wrap(Map.get(&1, :field))) ++
          Enum.map(normalized.order_by, & &1.field),
        &{&1.id, &1}
      )

    with false <- unplanned?(normalized),
         {:ok, spec} <- suggest(normalized),
         index = %{
           id: nil,
           field_ids: Enum.map(spec, &spec_field/1),
           kinds: Enum.map(spec, &fields[spec_field(&1)].type),
           descending: Enum.map(spec, &match?({_id, :desc}, &1))
         },
         {:ok, %{residual_count: 0}} <- match(index, normalized.order_by, conditions),
         :ok <- creatable(index, Map.values(fields)),
         false <- Enum.any?(indexes, &(spec(&1) == spec)) do
      public_spec(spec)
    else
      _ -> nil
    end
  end

  defp creatable(index, fields) do
    by_id = Map.new(fields, &{&1.id, &1})
    validate!("suggestion", Enum.map(index.field_ids, &by_id[&1]), index.descending)
  rescue
    ArgumentError -> :error
  end

  defp spec_field({id, :desc}), do: id
  defp spec_field(id), do: id

  defp one_multi_value(fields) do
    {multi, single} = Enum.split_with(fields, &(&1.type in @multi_value_types))
    single ++ Enum.take(multi, 1)
  end

  ## Live pages

  @doc """
  The keys of the index a query's first page read through `plan` covers, rows following it,
  `last_key` the stored key its last row was read at (`candidates/5`): `%{index_id, low,
  high}`, from `low` to `high` (both as stored keys). A row not on the page can enter it only
  with a key in between.
  """
  def page_range(plan, last_key) when is_list(last_key) do
    prefix = Enum.take(last_key, length(plan.equal))

    {low, high} =
      if plan.reverse do
        # From the last row's value up: backwards, every value after it and its ties before it
        # come first. Past the values, the rows without one.
        case Enum.at(last_key, length(prefix)) do
          nil -> {prefix, prefix ++ List.duplicate(nil, 16)}
          value -> {prefix ++ [value], prefix ++ List.duplicate(nil, 16)}
        end
      else
        {prefix, last_key}
      end

    %{index_id: plan.index_id, low: low, high: high}
  end

  @doc """
  Which of `row_ids` (16-byte binaries, as the change log has them) have a key in the index
  `index_id` within each of `ranges` (`page_range/2`), as they are now:
  `{:ok, %{position => MapSet of row ids}}`, positions counted from 1, or `:dropped` when the
  index is gone.
  """
  def entering(index_id, row_ids, ranges) do
    sql = """
    WITH keys AS (
      SELECT row.id AS row_id, key
      FROM table_row_index_kinds AS kinds
      JOIN table_rows AS row ON row.id = ANY($2) AND row.table_id = kinds.table_id,
      table_row_index_keys(kinds.kinds, kinds.field_ids, kinds.descending, row.cell_values,
        table_row_index_row_fields(row.title, row.created_at, row.updated_at, row.created_by, row.number),
        row.rank) AS key
      WHERE kinds.id = $1 AND row.alive
    ),
    ranges AS (
      SELECT range.position,
        ARRAY(SELECT element FROM jsonb_array_elements_text(range.value -> 0)
              WITH ORDINALITY AS low(element, at) ORDER BY at)::text[] AS low,
        ARRAY(SELECT element FROM jsonb_array_elements_text(range.value -> 1)
              WITH ORDINALITY AS high(element, at) ORDER BY at)::text[] AS high
      FROM jsonb_array_elements($3::text::jsonb) WITH ORDINALITY AS range(value, position)
    )
    SELECT EXISTS (SELECT 1 FROM table_row_indexes WHERE id = $1), found.position, found.row_id
    FROM (SELECT 1) AS one
    LEFT JOIN (
      SELECT DISTINCT ranges.position, keys.row_id
      FROM keys JOIN ranges
        ON keys.key #{@collation} >= ranges.low #{@collation}
        AND keys.key #{@collation} <= ranges.high #{@collation}
    ) AS found ON TRUE
    """

    params = [
      uuid(index_id),
      Enum.to_list(row_ids),
      Jason.encode!(Enum.map(ranges, &[&1.low, &1.high]))
    ]

    case query!(sql, params).rows do
      [[false | _] | _] ->
        :dropped

      rows ->
        {:ok,
         rows
         |> Enum.filter(fn [_present, position, _row] -> position end)
         |> Enum.group_by(fn [_, position, _] -> position end, fn [_, _, row] -> row end)
         |> Map.new(fn {position, rows} -> {position, MapSet.new(rows)} end)}
    end
  end

  ## Reading

  @doc """
  The next `limit` rows of a plan after `cursor_keys` (as `Backend.Tables.RowQuery` builds
  them: the sort values, or the manual rank, then the row id) that match its residual filter,
  as `{:ok, [%{id, keys}]}` in query order, or `:dropped` when the index no longer exists. One
  statement reads them, so they come from one snapshot.
  """
  def candidates(workspace_id, table_id, plan, cursor_keys, limit) do
    state = %{params: [], filter_bindings: %{}}
    {index, state} = param(state, uuid(plan.index_id))
    # As text, as `RowQuery.compile_row_filter/4` takes them.
    {workspace, state} = param(state, workspace_id)
    {table, state} = param(state, table_id)
    {prefix, state} = prefix_sql(plan.equal, state)

    {joins, residual, state} =
      if plan.residual do
        RowQuery.compile_row_filter(plan.residual, workspace, table, state)
      else
        {[], "", state}
      end

    {limit_param, state} = param(state, limit)

    scope = %{
      index: index,
      workspace: workspace,
      table: table,
      prefix: prefix,
      joins: joins,
      residual: residual,
      limit: limit_param
    }

    {parts, state} =
      if plan.reverse,
        do: backward_parts(plan, scope, cursor_keys, state),
        else: forward_parts(plan, scope, cursor_keys, state)

    case parts do
      [] -> {:ok, []}
      parts -> read(plan, scope, parts, state)
    end
  end

  defp read(plan, scope, parts, state) do
    parts =
      parts
      |> Enum.with_index(1)
      |> Enum.map(fn
        {{:values_below, conditions}, position} ->
          "(#{values_below_sql(scope, position, length(plan.equal) + 1, conditions)})"

        {{conditions, order}, position} ->
          "(#{part_sql(scope, position, conditions, order)})"
      end)

    sql = """
    SELECT live_index.present, found.row_id::text, found.value_key
    FROM (SELECT EXISTS (SELECT 1 FROM table_row_indexes WHERE id = #{scope.index}) AS present) AS live_index
    LEFT JOIN LATERAL (
      #{Enum.join(parts, "\nUNION ALL\n")}
    ) AS found ON TRUE
    ORDER BY found.part, #{read_order(plan)}, found.row_id
    LIMIT #{scope.limit}
    """

    case query!(sql, state.params).rows do
      [[false | _] | _] ->
        :dropped

      rows ->
        skip = length(plan.equal)

        {:ok,
         for [true, id, key] <- rows, id do
           %{id: id, keys: decode_rest(plan, Enum.drop(key, skip)) ++ [id], stored_key: key}
         end}
    end
  end

  # Backwards, the sorted values from the last, each value's rows in the index's order: by
  # rank, as the query breaks ties.
  defp read_order(%{reverse: true, equal: equal}) do
    value = length(equal) + 1
    "(found.value_key[1:#{value}]) #{@collation} DESC, found.value_key #{@collation}"
  end

  defp read_order(_plan), do: "found.value_key #{@collation}"

  # One part of the index read in order: live rows matching the conditions the index doesn't
  # cover, looked up by id for each entry (`LIMIT 1` keeps the planner from scanning the
  # table's rows instead).
  defp part_sql(scope, position, conditions, order) do
    """
    SELECT #{position} AS part, entry.value_key, entry.row_id
    FROM table_row_index_entries AS entry
    CROSS JOIN LATERAL (
      SELECT 1 FROM table_rows AS row
      #{Enum.join(scope.joins, "\n")}
      WHERE row.id = entry.row_id AND row.workspace_id = #{scope.workspace}::text::uuid
        AND row.table_id = #{scope.table}::text::uuid AND row.alive
        #{if scope.residual == "", do: "", else: "AND (#{scope.residual})"}
      LIMIT 1
    ) AS live
    WHERE entry.index_id = #{scope.index}
      #{Enum.map_join(conditions, "\n", &"AND #{&1}")}
    ORDER BY #{order}
    LIMIT #{scope.limit}
    """
  end

  # The sorted values matching `conditions` from the highest down, each value's rows in the
  # index's order (by rank, as the query breaks ties): the next value is looked up when a
  # value's rows run out, so a page reads its rows without sorting a large tie (a checkbox, a
  # status). A value is its key's first `size` elements; its keys are all longer. The values
  # are walked, counting their rows, until they hold a page; those rows are then sorted, so the
  # page doesn't depend on the order the statement runs in.
  defp values_below_sql(scope, position, size, conditions) do
    where = Enum.map_join(conditions, "\n", &"AND #{&1}")

    next_value = fn below ->
      """
      SELECT entry.value_key[1:#{size}] FROM table_row_index_entries AS entry
      WHERE entry.index_id = #{scope.index} #{where} #{below}
      ORDER BY entry.value_key #{@collation} DESC LIMIT 1
      """
    end

    rows_of = fn value ->
      part_sql(
        scope,
        position,
        [
          "entry.value_key > #{key_sql(value)}",
          "entry.value_key < #{after_all(value)}"
        ],
        "entry.value_key #{@collation}, entry.row_id"
      )
    end

    count_of = fn value -> "(SELECT count(*) FROM (#{rows_of.(value)}) AS counted)" end

    """
    SELECT #{position} AS part, tie.value_key, tie.row_id
    FROM (
      WITH RECURSIVE tie_values(value_key, depth, found) AS (
        SELECT first.value_key, 1, #{count_of.("first.value_key")}
        FROM (#{next_value.("")}) AS first(value_key)
        UNION ALL
        SELECT below.value_key, tie_values.depth + 1,
          tie_values.found + #{count_of.("below.value_key")}
        FROM tie_values
        CROSS JOIN LATERAL (
          SELECT (#{next_value.("AND entry.value_key < tie_values.value_key")}) AS value_key
        ) AS below
        WHERE tie_values.value_key IS NOT NULL AND tie_values.found < #{scope.limit}
      )
      SELECT value_key, depth FROM tie_values WHERE value_key IS NOT NULL
    ) AS tie_value
    CROSS JOIN LATERAL (#{rows_of.("tie_value.value_key")}) AS tie
    ORDER BY tie_value.depth, tie.value_key #{@collation}, tie.row_id
    LIMIT #{scope.limit}
    """
  end

  # In the index's order: the part with the plan's values, within its bounds, after the cursor.
  defp forward_parts(plan, scope, cursor_keys, state) do
    {range, state} = range_sql(plan, scope.prefix, state)

    {cursor, state} =
      case cursor_keys do
        nil ->
          {[], state}

        keys ->
          {values, [row_id]} = Enum.split(keys, -1)
          {key, state} = cursor_key(plan, scope.prefix, values, state)
          {row, state} = param(state, uuid(row_id))
          {["(entry.value_key, entry.row_id) > (#{key}, #{row})"], state}
      end

    {[{range ++ cursor, "entry.value_key #{@collation}, entry.row_id"}], state}
  end

  # Backwards over the one sorted field, ties in the index's order as the query orders them:
  # its values from the last, then the rows without one.
  defp backward_parts(plan, scope, cursor_keys, state) do
    {range, state} = range_sql(%{plan | bounds: plan.bounds || :present}, scope.prefix, state)
    missing_value = "#{scope.prefix} || ARRAY[NULL]::text[]"

    missing = [
      "entry.value_key > #{key_sql(missing_value)}",
      "entry.value_key < #{after_all(missing_value)}"
    ]

    in_order = "entry.value_key #{@collation}, entry.row_id"
    with_missing = is_nil(plan.bounds)

    case cursor_keys do
      nil ->
        parts = [{:values_below, range}]
        {if(with_missing, do: parts ++ [{missing, in_order}], else: parts), state}

      [nil, _rank, row_id] = keys ->
        {key, state} = cursor_key(plan, scope.prefix, Enum.drop(keys, -1), state)
        {row, state} = param(state, uuid(row_id))
        parts = [{missing ++ ["(entry.value_key, entry.row_id) > (#{key}, #{row})"], in_order}]
        {if(with_missing, do: parts, else: []), state}

      [value, _rank, row_id] = keys ->
        {key, state} = cursor_key(plan, scope.prefix, Enum.drop(keys, -1), state)
        {value_key, state} = cursor_key(plan, scope.prefix, [value], state)
        {row, state} = param(state, uuid(row_id))

        # The rest of the cursor's value, then the values below it: each a range of the index.
        parts = [
          {[
             "(entry.value_key, entry.row_id) > (#{key}, #{row})",
             "entry.value_key < #{after_all(value_key)}"
           ], in_order},
          {:values_below, range ++ ["entry.value_key < #{value_key}"]}
        ]

        {if(with_missing, do: parts ++ [{missing, in_order}], else: parts), state}
    end
  end

  # The part of the index with the plan's values and within its bounds (`:present`: values
  # only).
  defp range_sql(%{equal: [], bounds: nil}, _prefix, state), do: {[], state}

  defp range_sql(%{bounds: nil}, prefix, state),
    do:
      {["entry.value_key >= #{key_sql(prefix)}", "entry.value_key < #{after_all(prefix)}"], state}

  defp range_sql(%{bounds: bounds}, prefix, state) do
    # Present values only: a bound excludes empty ones, which sort last.
    present = [
      "entry.value_key >= #{key_sql(prefix)}",
      "entry.value_key < #{key_sql("#{prefix} || ARRAY[NULL]::text[]")}"
    ]

    {terms, state} =
      case bounds do
        :present ->
          {[], state}

        %{kind: kind, descending: desc, bounds: bounds} ->
          Enum.map_reduce(bounds, state, fn {operator, value}, current ->
            {element, current} = element_sql(kind, component_json(kind, value), desc, current)
            key = "#{prefix} || ARRAY[#{element}]"
            # A descending field's digits are inverted: its bounds turn around.
            operator = if desc, do: flip(operator), else: operator

            # Keys continue after the bounded field.
            term =
              case operator do
                ">" -> "entry.value_key >= #{after_all(key)}"
                ">=" -> "entry.value_key >= #{key_sql(key)}"
                "<" -> "entry.value_key < #{key_sql(key)}"
                "<=" -> "entry.value_key < #{after_all(key)}"
              end

            {term, current}
          end)
      end

    {present ++ terms, state}
  end

  defp flip(">"), do: "<"
  defp flip(">="), do: "<="
  defp flip("<"), do: ">"
  defp flip("<="), do: ">="

  defp key_sql(expression), do: "(#{expression}) #{@collation}"

  # A key after every key that starts with `expression`: missing elements sort last, and a
  # key holds fewer than 16 of them.
  defp after_all(expression),
    do: key_sql("#{expression} || array_fill(NULL::text, ARRAY[16])")

  # The key of the cursor's row, or its start, rebuilt from its values (`RowQuery`'s sort
  # values, then its rank).
  defp cursor_key(plan, prefix, values, state) do
    {sorted, rank} = Enum.split(values, length(plan.rest))

    {elements, state} =
      Enum.zip(plan.rest, sorted)
      |> Enum.map_reduce(state, fn
        {_field, nil}, current -> {"NULL::text", current}
        {{_id, kind, desc}, value}, current -> cursor_element(kind, value, desc, current)
      end)

    {elements, state} =
      case rank do
        [] ->
          {elements, state}

        [rank] ->
          {rank_param, state} = param(state, to_string(rank))
          {elements ++ ["table_row_index_rank(#{rank_param}::text::bigint)"], state}
      end

    {key_sql("#{prefix} || ARRAY[#{Enum.join(elements, ", ")}]::text[]"), state}
  end

  # Cursor values are what the query sorts by: lower-case text, an option's lower-case rank,
  # a creator's id; else what the component function takes.
  defp cursor_element(kind, value, _desc, state) when kind in @text_types do
    {value_param, state} = param(state, value)
    {"left(lower(#{value_param}::text), 200)", state}
  end

  defp cursor_element(kind, value, _desc, state) when kind in [:select, :status, :created_by] do
    {value_param, state} = param(state, value)
    {"#{value_param}::text", state}
  end

  defp cursor_element(kind, value, desc, state),
    do: element_sql(kind, component_json(kind, cursor_input(kind, value)), desc, state)

  defp prefix_sql([], state), do: {"'{}'::text[]", state}

  defp prefix_sql(equal, state) do
    {elements, state} =
      Enum.map_reduce(equal, state, fn {kind, json, desc}, current ->
        element_sql(kind, json, desc, current)
      end)

    {"ARRAY[#{Enum.join(elements, ", ")}]::text[]", state}
  end

  defp element_sql(kind, json, desc, state) do
    {kind_param, state} = param(state, Atom.to_string(kind))
    {value_param, state} = param(state, json)

    {"table_row_index_component(#{kind_param}, #{value_param}::text::jsonb, #{desc})", state}
  end

  # Filter and cursor values as JSON, as `RowQuery` normalizes them: numbers as decimal
  # strings, times as ISO 8601 strings, checkboxes as booleans.
  defp component_json(kind, value) when kind in [:number, :unique_id], do: to_string(value)
  defp component_json(_kind, value), do: Jason.encode!(value)

  # Cursor times are UTC without an offset (`NaiveDateTime`).
  defp cursor_input(kind, value) when kind in [:datetime, :created_time, :last_edited_time] do
    if String.ends_with?(value, "Z") or String.length(value) == 10, do: value, else: value <> "Z"
  end

  defp cursor_input(_kind, value), do: value

  # The cursor values of a key after its matched prefix: the sorted fields', then the rank.
  defp decode_rest(plan, elements) do
    {sorted, [rank]} = Enum.split(elements, length(plan.rest))
    {rank, ""} = Integer.parse(rank, 16)

    Enum.zip_with(plan.rest, sorted, fn {_id, kind, desc}, element ->
      decode_element(kind, desc, element)
    end) ++ [rank |> Bitwise.bxor(0x8000000000000000) |> signed64() |> Integer.to_string()]
  end

  defp decode_element(_kind, _desc, nil), do: nil
  defp decode_element(:boolean, desc, element), do: element == "1" != desc

  defp decode_element(:number, desc, <<high::binary-16, low::binary-16>>) do
    {high, ""} = Integer.parse(high, 16)
    {low, ""} = Integer.parse(low, 16)
    {high, low} = if desc, do: {invert64(high), invert64(low)}, else: {high, low}
    scaled = Bitwise.bsl(high, 64) + low - Bitwise.bsl(1, 127)
    sign = if scaled < 0, do: -1, else: 1

    %Decimal{sign: sign, coef: abs(scaled), exp: -18}
    |> Decimal.normalize()
    |> Decimal.to_string(:normal)
  end

  defp decode_element(:unique_id, desc, element) do
    {number, ""} = Integer.parse(element, 16)
    number = if desc, do: invert64(number), else: number
    number |> Bitwise.bxor(0x8000000000000000) |> signed64() |> Integer.to_string()
  end

  defp decode_element(kind, desc, element)
       when kind in [:datetime, :created_time, :last_edited_time] do
    {micros, ""} = Integer.parse(element, 16)
    micros = if desc, do: invert64(micros), else: micros
    micros = micros |> Bitwise.bxor(0x8000000000000000) |> signed64()

    micros
    |> DateTime.from_unix!(:microsecond)
    |> DateTime.to_naive()
    |> NaiveDateTime.to_iso8601()
  end

  defp decode_element(_kind, _desc, element), do: element

  defp invert64(value), do: Bitwise.bxor(value, 0xFFFFFFFFFFFFFFFF)

  defp signed64(value) when value >= 0x8000000000000000, do: value - 0x10000000000000000
  defp signed64(value), do: value

  defp param(state, value) do
    params = state.params ++ [value]
    {"$#{length(params)}", %{state | params: params}}
  end

  defp uuid(value), do: Ecto.UUID.dump!(value)

  defp query!(sql, params), do: Ecto.Adapters.SQL.query!(Repo, sql, params, timeout: :infinity)
end
