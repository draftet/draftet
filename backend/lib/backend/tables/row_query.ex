defmodule Backend.Tables.RowQuery do
  import Ecto.Query

  alias Backend.Blocks.Block
  alias Backend.Tables.{CellValue, Field, Row, RowIndexes, RowValues}
  alias Backend.{Authz, Repo}

  @default_limit 50
  @max_limit 200
  @max_filter_conditions 20
  @max_filter_depth 3
  @max_order_fields 3
  @max_scan_multiplier 20
  @cursor_salt "table-row-query-v1"
  # A page pinned to its range (`endCursor`) holds every row in it, at most this many; past
  # twice its limit it names where to split it (`splitCursor`).
  @max_pinned_rows 1_000
  @groupable_types [:status, :select, :boolean, :person]
  @status_group_order %{"to_do" => 0, "in_progress" => 1, "complete" => 2}
  @default_group_limit 25
  @max_group_limit 100
  @max_groups 40

  @doc """
  Computes grouped row buckets and accurate authorized per-group totals for a table view.
  Supports `status`, `select`, `boolean`, and `person` fields, respecting filters, sort order,
  `hideEmptyGroups`, `groupOrder`, and per-row restricted access.
  """
  def query_groups(workspace_id, %Block{} = table, view, user, params) do
    fields = live_fields(workspace_id, table.id)
    group_field_id = Map.get(params, "groupByFieldId") || view_property(view, "groupByFieldId", nil)

    group_field =
      Enum.find(fields, fn f -> f.id == group_field_id and f.type in @groupable_types end) ||
        raise ArgumentError, "groupByFieldId must reference a status, select, boolean, or person field"

    hide_empty =
      case Map.fetch(params, "hideEmptyGroups") do
        {:ok, val} -> val == true
        :error -> view_property(view, "hideEmptyGroups", false) == true
      end

    group_order =
      case Map.fetch(params, "groupOrder") do
        {:ok, list} when is_list(list) -> list
        _ -> view_property(view, "groupOrder", [])
      end

    per_group_limit =
      case Map.get(params, "perGroupLimit") do
        n when is_integer(n) -> n |> max(1) |> min(@max_group_limit)
        s when is_binary(s) ->
          case Integer.parse(s) do
            {n, ""} -> n |> max(1) |> min(@max_group_limit)
            _ -> @default_group_limit
          end
        _ -> @default_group_limit
      end

    normalized = prepare(workspace_id, table, view, user, params)

    Authz.with_cache(fn ->
      counts_by_key = count_groups_authorized(workspace_id, table, user, normalized, group_field)
      buckets = build_group_buckets(workspace_id, group_field, counts_by_key, group_order, hide_empty)
      base_filter = public_filter(normalized.filter)
      base_order = Enum.map(normalized.order_by, &public_order/1)

      groups =
        buckets
        |> Enum.take(@max_groups)
        |> Enum.map(fn bucket ->
          group_filter = merge_raw_filters(base_filter, bucket.filter_condition)

          if bucket.total_count == 0 do
            %{
              key: bucket.key,
              label: bucket.label,
              color: bucket.color,
              statusGroup: bucket.status_group,
              cellValue: bucket.cell_value,
              isEmptyGroup: bucket.is_empty_group,
              filter: group_filter,
              totalCount: 0,
              rows: [],
              page: %{limit: per_group_limit, hasMore: false, nextCursor: nil}
            }
          else
            group_params = %{
              "filter" => group_filter,
              "orderBy" => base_order,
              "limit" => per_group_limit
            }

            result = query(workspace_id, table, view, user, group_params)

            %{
              key: bucket.key,
              label: bucket.label,
              color: bucket.color,
              statusGroup: bucket.status_group,
              cellValue: bucket.cell_value,
              isEmptyGroup: bucket.is_empty_group,
              filter: group_filter,
              totalCount: bucket.total_count,
              rows: result.rows,
              page: result.page
            }
          end
        end)

      %{
        groupByFieldId: group_field.id,
        groups: groups,
        query: %{filter: base_filter, orderBy: base_order}
      }
    end)
  end

  defp count_groups_authorized(workspace_id, table, user, normalized, group_field) do
    state = %{params: [], filter_bindings: %{}}
    {workspace_param, state} = add_param(state, workspace_id)
    {table_param, state} = add_param(state, table.id)
    {field_param, state} = add_param(state, group_field.id)

    execution_filter = optimize_filter(normalized.filter)
    {filter_joins, state} = compile_filter_joins(execution_filter, workspace_param, table_param, state)
    {filter_sql, state} = compile_filter(execution_filter, state)

    group_expr =
      case group_field.type do
        type when type in [:status, :select] ->
          "row.cell_values ->> #{field_param}::text"

        :boolean ->
          "CASE WHEN row.cell_values -> #{field_param}::text = 'true'::jsonb THEN 'true' ELSE 'false' END"

        :person ->
          "CASE WHEN jsonb_typeof(row.cell_values -> #{field_param}::text) = 'array' AND jsonb_array_length(row.cell_values -> #{field_param}::text) > 0 THEN row.cell_values -> #{field_param}::text ->> 0 ELSE NULL END"
      end

    unrestricted_sql = """
    SELECT #{group_expr} AS group_key, COUNT(*)::bigint
    FROM table_rows AS row
    #{Enum.join(filter_joins, "\n")}
    WHERE row.workspace_id = #{workspace_param}::text::uuid
      AND row.table_id = #{table_param}::text::uuid
      AND row.alive = TRUE
      AND row.restricted = FALSE
      #{if filter_sql == "", do: "", else: "AND (#{filter_sql})"}
    GROUP BY 1
    """

    unrestricted_counts =
      Ecto.Adapters.SQL.query!(Repo, unrestricted_sql, state.params).rows
      |> Enum.reduce(%{}, fn [key, count], acc ->
        Map.update(acc, normalize_group_key(group_field, key), count, &(&1 + count))
      end)

    restricted_sql = """
    SELECT #{group_expr} AS group_key, row.id
    FROM table_rows AS row
    #{Enum.join(filter_joins, "\n")}
    WHERE row.workspace_id = #{workspace_param}::text::uuid
      AND row.table_id = #{table_param}::text::uuid
      AND row.alive = TRUE
      AND row.restricted = TRUE
      #{if filter_sql == "", do: "", else: "AND (#{filter_sql})"}
    """

    restricted_rows = Ecto.Adapters.SQL.query!(Repo, restricted_sql, state.params).rows

    if restricted_rows == [] do
      unrestricted_counts
    else
      restricted_ids = Enum.map(restricted_rows, fn [_k, id] -> Ecto.UUID.load!(id) end)

      viewable_ids =
        Repo.all(
          from b in Block,
            where: b.workspace_id == ^workspace_id and b.id in ^restricted_ids
        )
        |> Authz.filter_viewable_blocks(user)
        |> MapSet.new(& &1.id)

      Enum.reduce(restricted_rows, unrestricted_counts, fn [key, raw_id], acc ->
        id = Ecto.UUID.load!(raw_id)

        if MapSet.member?(viewable_ids, id) do
          Map.update(acc, normalize_group_key(group_field, key), 1, &(&1 + 1))
        else
          acc
        end
      end)
    end
  end

  defp normalize_group_key(%Field{type: type, options: options}, raw)
       when type in [:status, :select] do
    valid = MapSet.new(options || [], & &1.id)
    if is_binary(raw) and MapSet.member?(valid, raw), do: raw, else: "__none__"
  end

  defp normalize_group_key(%Field{type: :boolean}, "true"), do: "true"
  defp normalize_group_key(%Field{type: :boolean}, _), do: "false"

  defp normalize_group_key(%Field{type: :person}, raw) when is_binary(raw) and raw != "", do: raw
  defp normalize_group_key(%Field{type: :person}, _), do: "__none__"

  defp build_group_buckets(workspace_id, %Field{type: type} = field, counts, group_order, hide_empty) do
    base_buckets =
      case type do
        t when t in [:status, :select] ->
          options =
            if t == :status do
              Enum.sort_by(field.options || [], fn opt ->
                {Map.get(@status_group_order, opt.group, 99), opt.rank || "", opt.id}
              end)
            else
              Enum.sort_by(field.options || [], fn opt -> {opt.rank || "", opt.id} end)
            end

          option_buckets =
            Enum.map(options, fn opt ->
              %{
                key: opt.id,
                label: opt.name,
                color: opt.color || "gray",
                status_group: opt.group,
                cell_value: opt.id,
                is_empty_group: false,
                total_count: Map.get(counts, opt.id, 0),
                filter_condition: %{
                  "fieldId" => field.id,
                  "operator" => "equals",
                  "value" => opt.id
                }
              }
            end)

          none_count = Map.get(counts, "__none__", 0)

          if none_count > 0 do
            option_buckets ++
              [
                %{
                  key: "__none__",
                  label: "No #{field.name}",
                  color: "gray",
                  status_group: nil,
                  cell_value: nil,
                  is_empty_group: true,
                  total_count: none_count,
                  filter_condition: %{"fieldId" => field.id, "operator" => "is_empty"}
                }
              ]
          else
            option_buckets
          end

        :boolean ->
          [
            %{
              key: "true",
              label: field.name,
              color: "green",
              status_group: nil,
              cell_value: true,
              is_empty_group: false,
              total_count: Map.get(counts, "true", 0),
              filter_condition: %{
                "fieldId" => field.id,
                "operator" => "equals",
                "value" => true
              }
            },
            %{
              key: "false",
              label: "Not #{field.name}",
              color: "gray",
              status_group: nil,
              cell_value: false,
              is_empty_group: false,
              total_count: Map.get(counts, "false", 0),
              filter_condition: %{
                "fieldId" => field.id,
                "operator" => "equals",
                "value" => false
              }
            }
          ]

        :person ->
          person_ids =
            counts
            |> Map.keys()
            |> Enum.reject(&(&1 == "__none__"))
            |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1)))

          users_by_id =
            if person_ids == [] do
              %{}
            else
              Repo.all(
                from u in Backend.Accounts.WorkspaceUser,
                  where: u.workspace_id == ^workspace_id and u.id in ^person_ids,
                  select: {u.id, u.name}
              )
              |> Map.new()
            end

          person_buckets =
            person_ids
            |> Enum.map(fn uid ->
              %{
                key: uid,
                label: Map.get(users_by_id, uid, uid),
                color: "blue",
                status_group: nil,
                cell_value: [uid],
                is_empty_group: false,
                total_count: Map.get(counts, uid, 0),
                filter_condition: %{
                  "fieldId" => field.id,
                  "operator" => "contains",
                  "value" => uid
                }
              }
            end)
            |> Enum.sort_by(&String.downcase(&1.label))

          none_count = Map.get(counts, "__none__", 0)

          if none_count > 0 or person_buckets == [] do
            person_buckets ++
              [
                %{
                  key: "__none__",
                  label: "Unassigned",
                  color: "gray",
                  status_group: nil,
                  cell_value: nil,
                  is_empty_group: true,
                  total_count: none_count,
                  filter_condition: %{"fieldId" => field.id, "operator" => "is_empty"}
                }
              ]
          else
            person_buckets
          end
      end

    ordered =
      if is_list(group_order) and group_order != [] do
        rank = group_order |> Enum.with_index() |> Map.new()
        {known, rest} = Enum.split_with(base_buckets, &Map.has_key?(rank, &1.key))
        Enum.sort_by(known, &Map.fetch!(rank, &1.key)) ++ rest
      else
        base_buckets
      end

    if hide_empty, do: Enum.filter(ordered, &(&1.total_count > 0)), else: ordered
  end

  defp merge_raw_filters(nil, right), do: right
  defp merge_raw_filters(left, nil), do: left

  defp merge_raw_filters(left, right) when is_map(left) and map_size(left) == 0, do: right

  defp merge_raw_filters(left, right) do
    %{"operator" => "and", "conditions" => [left, right]}
  end

  # Text sorts in ICU's English order (`en-x-icu`), whatever the database's locale, so devices
  # sorting their copy (`tableQuery.mjs`) agree, by its first 200 characters in lower case,
  # then by row id: what an index entry can hold (`RowIndexes`), so indexes sort alike.
  @text_operators ~w(equals not_equals contains starts_with is_empty is_not_empty)
  @ordered_operators ~w(equals not_equals greater_than greater_than_or_equal less_than less_than_or_equal between is_empty is_not_empty)
  @option_operators ~w(equals not_equals in not_in is_empty is_not_empty)
  @collection_operators ~w(contains contains_any contains_all is_empty is_not_empty)
  @boolean_operators ~w(equals not_equals)

  def query(workspace_id, %Block{} = table, view, user, params) do
    normalized = prepare(workspace_id, table, view, user, params)

    fingerprint = fingerprint(table.id, view && view.id, normalized)
    cursor_keys = decode_cursor(Map.get(params, "cursor"), fingerprint)
    # A pinned page ends at `endCursor`, or with `openEnd` at the end of the query: the last page.
    end_keys =
      if params["openEnd"] == true and is_nil(params["endCursor"]),
        do: :open,
        else: decode_cursor(Map.get(params, "endCursor"), fingerprint)

    source = candidate_source(table.id, normalized)

    read = fn ->
      Authz.with_cache(fn ->
        collect_page(
          workspace_id,
          table,
          view,
          user,
          normalized,
          fingerprint,
          cursor_keys,
          source,
          end_keys
        )
      end)
    end

    # An index read without a filter to check, or a read in an order the table keeps, reads
    # only its page; any other may scan the table, and stops at a time limit.
    if bounded?(source, normalized) do
      read.()
    else
      ms = read_timeout()
      Repo.with_statement_timeout(ms, too_slow(table, normalized, ms), read)
    end
  end

  defp bounded?({:index, %{residual: nil}}, _normalized), do: true

  defp bounded?({:sql, _reason}, normalized), do: RowIndexes.order_alone?(normalized)

  defp bounded?(_source, _normalized), do: false

  @doc """
  How long a read that may scan a table has, in milliseconds: an app function's (within
  `Backend.Functions.Cache`) 1 s, as long as Convex gives its code, any other 5 s
  (`:read_timeouts` sets them).
  """
  def read_timeout do
    timeouts = Application.get_env(:backend, :read_timeouts, %{})

    if Backend.Functions.Cache.active?(),
      do: Map.get(timeouts, :function, 1_000),
      else: Map.get(timeouts, :editor, 5_000)
  end

  defp too_slow(table, normalized, ms) do
    took = "Reading #{table.text} took more than #{ms / 1000} s"

    case RowIndexes.status(table.id, normalized) do
      %{suggestion: %{fields: fields}} ->
        "#{took}: add an index on #{Enum.map_join(fields, ", ", &field_name(normalized, &1.fieldId))}"

      _none ->
        "#{took}: read it through an index"
    end
  end

  defp field_name(normalized, id) do
    fields =
      Enum.map(normalized.order_by, & &1.field) ++
        Enum.flat_map(fixed_conjuncts(normalized.filter), &List.wrap(Map.get(&1, :field)))

    case Enum.find(fields, &(&1.id == id)) do
      %{name: name} -> name
      nil -> id
    end
  end

  @doc """
  Which of `row_ids` the pinned page of `params` (its `cursor` to its `endCursor`, or to the
  end with `openEnd`) holds now: those its filter selects with keys in its range.
  """
  def page_holds(%Block{} = table, view, user, params, row_ids) do
    workspace_id = table.workspace_id
    normalized = prepare(workspace_id, table, view, user, params)
    fingerprint = fingerprint(table.id, view && view.id, normalized)
    start_keys = decode_cursor(Map.get(params, "cursor"), fingerprint)
    end_keys = decode_cursor(Map.get(params, "endCursor"), fingerprint)

    candidates =
      fetch_candidates_generic(
        workspace_id,
        table,
        view,
        Map.put(normalized, :row_ids, row_ids),
        start_keys,
        length(row_ids)
      )

    state = %{
      workspace_id: workspace_id,
      table: table,
      view: view,
      normalized: normalized,
      end_keys: end_keys
    }

    {held, _crossed_end} = within_end(state, candidates)
    Enum.map(held, & &1.id)
  end

  defp prepare(workspace_id, table, view, user, params) do
    fields = live_fields(workspace_id, table.id)

    params
    |> normalize(fields, view, user)
    |> Map.put(
      :use_view_positions,
      not is_nil(view) and manually_ordered?(view)
    )
  end

  @doc """
  The index plan (`RowIndexes.plan/2`) `query/5` reads `params` through for `user`, as
  `{:ok, plan}`, or `:none` when it reads them otherwise.
  """
  def index_plan(workspace_id, %Block{} = table, view, user, params) do
    case candidate_source(table.id, prepare(workspace_id, table, view, user, params)) do
      {:index, plan} -> {:ok, plan}
      _other -> :none
    end
  end

  @doc """
  How fast `view` is read (`RowIndexes.status/2`), with `params`' `filter` and `orderBy` in
  place of its own when given (what its bar sets).
  """
  def index_status(workspace_id, %Block{} = table, %Block{} = view, params \\ %{}) do
    {:ok, normalized} = index_query(workspace_id, table, view, params)
    RowIndexes.status(table.id, normalized)
  rescue
    # A filter that no longer fits the table's fields.
    ArgumentError ->
      %{
        level: "none",
        indexId: nil,
        suggestion: nil,
        unindexed: %{conditions: [], orderBy: []},
        indexes: []
      }
  end

  # A filter naming its reader is served alike for every reader.
  defp index_query(workspace_id, table, view, params) do
    fields = live_fields(workspace_id, table.id)
    by_id = Map.new(fields, &{&1.id, &1})
    params = Map.take(params, ["filter", "orderBy"])

    filter =
      resolve_variables(
        Map.get(params, "filter", view_filter(view)),
        by_id,
        %{id: "00000000-0000-0000-0000-000000000000"}
      )

    normalized =
      params
      |> Map.put("filter", filter)
      |> normalize(fields, view)
      |> Map.put(
        :use_view_positions,
        manually_ordered?(view)
      )

    {:ok, normalized}
  end

  # Where candidates come from: an index declared for it (`RowIndexes`), else SQL.
  defp candidate_source(table_id, normalized) do
    case RowIndexes.plan(table_id, normalized) do
      {:ok, plan} -> {:index, plan}
      :none -> {:sql, :no_index}
    end
  end

  defp resolve_variables(
         %{"operator" => operator, "conditions" => conditions} = filter,
         fields,
         user
       )
       when operator in ["and", "or"] and is_list(conditions) do
    Map.put(
      filter,
      "conditions",
      Enum.map(conditions, &resolve_variables(&1, fields, user))
    )
  end

  defp resolve_variables(
         %{"fieldId" => id, "value" => %{"dynamic" => "current_user"}} = filter,
         fields,
         user
       ) do
    case Map.get(fields, id) do
      %Field{type: type} when type in [:person, :created_by] ->
        Map.put(
          filter,
          "value",
          if(user, do: user.id, else: "00000000-0000-0000-0000-000000000000")
        )

      _ ->
        raise ArgumentError, "current_user is only supported for Person and Created by fields"
    end
  end

  defp resolve_variables(filter, _fields, _user), do: filter

  @doc """
  A query as `params` give it (`filter`, `orderBy`, `limit`, `rowIds`), the view's filter and
  sort where they give none (`view_filter/1`); the view's sort whatever they give once it is
  locked (`sortLocked`). A filter naming its reader (`{"dynamic": "current_user"}`) is read
  for `user`.
  """
  def normalize(params, fields, view, user \\ nil) when is_map(params) do
    # Rollups are computed for the rows read: they can't select or order rows.
    fields_by_id =
      Map.new(fields, fn field ->
        if field.type == :rollup,
          do: {field.id, {:computed, field}},
          else: {field.id, field}
      end)

    limit = normalize_limit(Map.get(params, "limit"))

    filter_input =
      if(Map.has_key?(params, "filter"),
        do: Map.get(params, "filter"),
        else: view_filter(view)
      )
      |> resolve_variables(Map.new(fields, &{&1.id, &1}), user)

    order_input =
      cond do
        view_property(view, "sortLocked", false) == true -> view_property(view, "sort", [])
        Map.has_key?(params, "orderBy") -> Map.get(params, "orderBy")
        Map.has_key?(params, "sort") -> Map.get(params, "sort")
        true -> view_property(view, "sort", [])
      end

    {filter, count} = normalize_filter(filter_input, fields_by_id, 1)

    if count > @max_filter_conditions,
      do: raise(ArgumentError, "filter may contain at most #{@max_filter_conditions} conditions")

    %{
      limit: limit,
      row_ids: normalize_row_ids(Map.get(params, "rowIds")),
      filter: filter,
      order_by: without_fixed_sorts(normalize_order(order_input, fields_by_id), filter)
    }
  end

  # A sort on a field the filter gives one exact value ("Score = 5") orders nothing: every row
  # has that value. Without it, an index over the filter's fields serves the rest of the sort.
  defp without_fixed_sorts(order_by, filter) do
    fixed =
      for %{field: %Field{id: id, type: type}, operator: "equals", value: value} <-
            fixed_conjuncts(filter),
          type in [
            :number,
            :unique_id,
            :boolean,
            :created_by,
            :datetime,
            :created_time,
            :last_edited_time
          ] and not is_nil(value),
          do: id

    Enum.reject(order_by, &(match?(%{field: %Field{}}, &1) and &1.field.id in fixed))
  end

  defp fixed_conjuncts(%{group: "and", conditions: conditions}),
    do: Enum.flat_map(conditions, &fixed_conjuncts/1)

  defp fixed_conjuncts(nil), do: []
  defp fixed_conjuncts(condition), do: [condition]

  defp collect_page(
         workspace_id,
         table,
         view,
         user,
         normalized,
         fingerprint,
         cursor_keys,
         source,
         end_keys
       ) do
    # A pinned page reads its whole range: all of its rows, not `limit` of them.
    rows = if end_keys, do: @max_pinned_rows, else: normalized.limit

    batch_size = max(normalized.limit * 2, 100)

    max_scanned = rows * @max_scan_multiplier

    collect_candidates(%{
      workspace_id: workspace_id,
      table: table,
      view: view,
      user: user,
      inherited_access: true,
      normalized: normalized,
      fingerprint: fingerprint,
      cursor_keys: cursor_keys,
      start_keys: cursor_keys,
      end_keys: end_keys,
      rows: rows,
      crossed_end: false,
      batch_size: batch_size,
      max_scanned: max_scanned,
      scanned: 0,
      authorized: [],
      exhausted: false,
      last_scanned_keys: cursor_keys,
      # The index keys rows were read at, by row id, read through an index.
      stored_keys: %{},
      # Where candidates come from: `{:index, plan}` (`RowIndexes.plan/2`) or `{:sql, reason}`.
      source: source,
      started: System.monotonic_time()
    })
  end

  defp collect_candidates(%{authorized: authorized, rows: rows} = state)
       when length(authorized) > rows do
    finish_page(state)
  end

  defp collect_candidates(%{exhausted: true} = state), do: finish_page(state)

  defp collect_candidates(%{scanned: scanned, max_scanned: maximum} = state)
       when scanned >= maximum,
       do: finish_page(state)

  defp collect_candidates(state) do
    remaining_scan = state.max_scanned - state.scanned
    fetch_limit = min(state.batch_size, remaining_scan)

    {candidates, fetched, state} = next_candidates(state, fetch_limit)
    {candidates, crossed_end} = within_end(state, candidates)

    rows = load_rows(state.workspace_id, state.table.id, Enum.map(candidates, & &1.id))

    # Pages only for the rows whose access is checked on its own.
    {shown, checked} = Enum.split_with(rows, &shown_without_check?(state, &1))
    rows_by_id = Map.new(shown ++ with_pages(checked), &{&1.id, &1})

    authorized =
      Enum.reduce(candidates, state.authorized, fn candidate, acc ->
        case Map.get(rows_by_id, candidate.id) do
          %Row{} = row ->
            if shown_without_check?(state, row) or
                 (row.page && Authz.can?(state.user, :view, row.page)),
               do: acc ++ [{row, candidate.keys}],
               else: acc

          nil ->
            acc
        end
      end)

    last_keys = candidates |> List.last() |> then(&if(&1, do: &1.keys, else: state.cursor_keys))

    collect_candidates(%{
      state
      | authorized: authorized,
        cursor_keys: last_keys,
        last_scanned_keys: last_keys,
        scanned: state.scanned + fetched,
        exhausted: fetched < fetch_limit or crossed_end,
        crossed_end: crossed_end
    })
  end

  # A pinned page's candidates up to its end, and whether they went past it: compared in SQL,
  # as the cursor compares, so text sorts as the database sorts it.
  defp within_end(%{end_keys: end_keys}, candidates) when end_keys in [nil, :open],
    do: {candidates, false}

  defp within_end(_state, []), do: {[], false}

  defp within_end(state, candidates) do
    ids = Enum.map(candidates, & &1.id)

    normalized =
      Map.merge(state.normalized, %{
        filter: nil,
        row_ids: ids
      })

    after_end =
      state.workspace_id
      |> fetch_candidates_generic(
        state.table,
        state.view,
        normalized,
        state.end_keys,
        length(ids)
      )
      |> MapSet.new(& &1.id)

    case Enum.find_index(candidates, &MapSet.member?(after_end, &1.id)) do
      nil -> {candidates, false}
      index -> {Enum.take(candidates, index), true}
    end
  end

  # Returns `{candidates, rows fetched, state}`.
  # An index dropped since the query was planned: SQL continues from the same cursor.
  defp next_candidates(%{source: {:index, plan}} = state, limit) do
    case RowIndexes.candidates(state.workspace_id, state.table.id, plan, state.cursor_keys, limit) do
      {:ok, candidates} ->
        stored_keys = Enum.into(candidates, state.stored_keys, &{&1.id, &1.stored_key})
        {candidates, length(candidates), %{state | stored_keys: stored_keys}}

      :dropped ->
        next_candidates(%{state | source: {:sql, :index_dropped}}, limit)
    end
  end

  defp next_candidates(state, limit) do
    candidates =
      fetch_candidates(
        state.workspace_id,
        state.table,
        state.view,
        state.normalized,
        state.cursor_keys,
        limit
      )

    {candidates, length(candidates), state}
  end

  # A pinned page: every row of its range. Past twice its limit, or when it couldn't read to
  # its end (too many rows, or too many scanned), where to split it in two.
  defp finish_page(%{end_keys: end_keys} = state) when not is_nil(end_keys) do
    rows_with_keys = Enum.take(state.authorized, state.rows)
    complete? = state.crossed_end or (state.exhausted and length(state.authorized) <= state.rows)

    split_keys =
      cond do
        not complete? and rows_with_keys != [] ->
          rows_with_keys |> List.last() |> elem(1)

        not complete? ->
          state.last_scanned_keys

        length(rows_with_keys) > state.normalized.limit * 2 ->
          rows_with_keys |> Enum.at(state.normalized.limit - 1) |> elem(1)

        true ->
          nil
      end

    end_cursor = if end_keys != :open, do: encode_cursor(state.fingerprint, end_keys)

    %{
      rows: Enum.map(rows_with_keys, &elem(&1, 0)),
      # A pinned page's range is its cursors (`Backend.LiveQueries`).
      index_range: nil,
      page: %{
        limit: state.normalized.limit,
        # The last page has rows after it only when it couldn't read them all.
        hasMore: end_keys != :open or not complete?,
        nextCursor: end_cursor,
        endCursor: end_cursor,
        splitCursor:
          if(split_keys && split_keys != state.start_keys,
            do: encode_cursor(state.fingerprint, split_keys)
          )
      },
      query: %{
        filter: public_filter(state.normalized.filter),
        orderBy: Enum.map(state.normalized.order_by, &public_order/1)
      }
    }
  end

  defp finish_page(state) do
    rows_with_keys = Enum.take(state.authorized, state.normalized.limit)
    has_more = length(state.authorized) > state.normalized.limit or not state.exhausted

    next_keys =
      if length(state.authorized) > state.normalized.limit do
        rows_with_keys |> List.last() |> elem(1)
      else
        state.last_scanned_keys
      end

    next_cursor =
      if has_more and next_keys,
        do: encode_cursor(state.fingerprint, next_keys),
        else: nil

    {path, reason} =
      case state.source do
        {:index, _plan} -> {:index, nil}
        {:sql, reason} -> {:sql, reason}
      end

    :telemetry.execute(
      [:backend, :row_query, :page],
      %{duration: System.monotonic_time() - state.started},
      %{path: path, reason: reason, table_id: state.table.id}
    )

    rows = Enum.map(rows_with_keys, &elem(&1, 0))

    %{
      rows: rows,
      # Read through an index with rows after it: the part of the index the page covers.
      index_range: index_range(state, has_more, List.last(rows)),
      page: %{
        limit: state.normalized.limit,
        hasMore: has_more,
        nextCursor: next_cursor
      },
      query: %{
        filter: public_filter(state.normalized.filter),
        orderBy: Enum.map(state.normalized.order_by, &public_order/1)
      }
    }
  end

  defp index_range(%{source: {:index, plan}, stored_keys: keys}, true, %Row{id: id}) do
    case keys do
      %{^id => key} when is_list(key) -> RowIndexes.page_range(plan, key)
      _ -> nil
    end
  end

  defp index_range(_state, _has_more, _last_row), do: nil

  @doc """
  The first `limit` candidate row ids of a normalized query read by SQL, without an index, in
  query order and before per-row authorization.
  """
  def sql_candidates(workspace_id, table, view, normalized, limit) do
    workspace_id
    |> fetch_candidates(table, view, normalized, nil, limit)
    |> Enum.map(& &1.id)
  end

  defp fetch_candidates(workspace_id, table, view, normalized, cursor_keys, limit),
    do: fetch_candidates_generic(workspace_id, table, view, normalized, cursor_keys, limit)

  defp fetch_candidates_generic(workspace_id, table, view, normalized, cursor_keys, limit) do
    state = %{params: [], filter_bindings: %{}}
    {workspace_param, state} = add_param(state, workspace_id)
    {table_param, state} = add_param(state, table.id)

    {rank_expression, state} =
      if view && normalized.use_view_positions do
        {view_param, state} = add_param(state, view.id)
        {"COALESCE((row.positions ->> #{view_param}::text)::bigint, row.rank)", state}
      else
        {"row.rank", state}
      end

    execution_filter = optimize_filter(normalized.filter)

    {filter_joins, state} =
      compile_filter_joins(execution_filter, workspace_param, table_param, state)

    {filter_sql, state} = compile_filter(execution_filter, state)
    {row_ids_sql, state} = compile_row_ids(normalized.row_ids, state)

    {orders, order_joins, state} = compile_orders(normalized.order_by, rank_expression, state)
    cursor = normalize_cursor_keys(cursor_keys, orders)
    {cursor_sql, state} = compile_cursor(cursor, orders, state)
    {limit_param, state} = add_param(state, limit)

    select_keys =
      orders
      |> Enum.drop(-1)
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {order, index} -> "#{order.expression} AS key_#{index}" end)

    select_sql = if select_keys == "", do: "row.id::text", else: "row.id::text, #{select_keys}"

    order_sql =
      Enum.map_join(orders, ", ", fn order ->
        "#{order.expression} #{String.upcase(order.direction)} NULLS #{String.upcase(order.nulls)}"
      end)

    sql = """
    SELECT #{select_sql}
    FROM table_rows AS row
    #{Enum.join(filter_joins, "\n")}
    #{Enum.join(order_joins, "\n")}
    WHERE row.workspace_id = #{workspace_param}::text::uuid
      AND row.table_id = #{table_param}::text::uuid
      AND row.alive = TRUE
      #{if row_ids_sql == "", do: "", else: "AND (#{row_ids_sql})"}
      #{if filter_sql == "", do: "", else: "AND (#{filter_sql})"}
      #{if cursor_sql == "", do: "", else: "AND (#{cursor_sql})"}
    ORDER BY #{order_sql}
    LIMIT #{limit_param}::integer
    """

    result = Ecto.Adapters.SQL.query!(Repo, sql, state.params)

    Enum.map(result.rows, fn [id | values] ->
      %{id: id, keys: cursor_keys(values, orders) ++ [id]}
    end)
  end

  defp compile_orders([], rank_expression, state) do
    orders = [order_descriptor(rank_expression, :integer, "asc", "last")]
    {orders ++ [row_id_order()], [], state}
  end

  # Rows that tie on every sort are in the manual order (`rank_expression`), then by id; a
  # unique id never ties.
  defp compile_orders(order_by, rank_expression, state) do
    {orders_and_joins, state} =
      order_by
      |> Enum.with_index(1)
      |> Enum.map_reduce(state, fn {order, index}, current ->
        {expression, type, joins, current} = order_expression(order.field, index, current)

        {{
           %{
             expression: expression,
             type: type,
             direction: order.direction,
             nulls: order.nulls,
             field_id: order.field.id
           },
           joins
         }, current}
      end)

    orders = Enum.map(orders_and_joins, &elem(&1, 0))
    joins = Enum.flat_map(orders_and_joins, &elem(&1, 1))

    ties = [order_descriptor(rank_expression, :integer, "asc", "last"), row_id_order()]

    {orders ++ ties, joins, state}
  end

  defp row_id_order,
    do: %{expression: "row.id", type: :uuid, direction: "asc", nulls: "last", field_id: nil}

  defp order_descriptor(expression, type, direction, nulls),
    do: %{expression: expression, type: type, direction: direction, nulls: nulls, field_id: nil}

  defp compile_cursor(nil, _orders, state), do: {"", state}

  defp compile_cursor(keys, orders, state) do
    {terms, state, _equalities} =
      Enum.zip(orders, keys)
      |> Enum.reduce({[], state, []}, fn {order, value}, {terms, current, equalities} ->
        {after_sql, equality_sql, current} = cursor_comparison(order, value, current)
        prefix = if equalities == [], do: "", else: Enum.join(equalities, " AND ") <> " AND "
        {terms ++ ["(#{prefix}#{after_sql})"], current, equalities ++ [equality_sql]}
      end)

    {Enum.join(terms, " OR "), state}
  end

  defp cursor_comparison(order, nil, state) do
    after_sql = if order.nulls == "first", do: "#{order.expression} IS NOT NULL", else: "FALSE"
    {after_sql, "#{order.expression} IS NULL", state}
  end

  defp cursor_comparison(order, value, state) do
    {parameter, state} = add_param(state, value)
    parameter = cast_param(parameter, order.type)
    operator = if order.direction == "asc", do: ">", else: "<"
    null_after = if order.nulls == "last", do: " OR #{order.expression} IS NULL", else: ""

    {
      "(#{order.expression} #{operator} #{parameter}#{null_after})",
      "#{order.expression} = #{parameter}",
      state
    }
  end

  defp normalize_cursor_keys(nil, _orders), do: nil

  defp normalize_cursor_keys(keys, orders) when length(keys) == length(orders), do: keys

  defp normalize_cursor_keys(_keys, _orders),
    do: raise(ArgumentError, "cursor does not match query ordering")

  defp compile_row_ids(nil, state), do: {"", state}

  defp compile_row_ids(row_ids, state) do
    {list, state} = uuid_parameter_list(row_ids, state)
    {"row.id IN (#{list})", state}
  end

  @doc """
  A normalized filter as SQL over `table_rows AS row`: `{joins, condition, state}`, with
  `workspace_param` and `table_param` the parameters holding the ids as text. `RowIndexes`
  checks the conditions its index doesn't cover with it, row by row.
  """
  def compile_row_filter(filter, workspace_param, table_param, state) do
    filter = optimize_filter(filter)
    state = Map.put_new(state, :filter_bindings, %{})
    {joins, state} = compile_filter_joins(filter, workspace_param, table_param, state)
    {condition, state} = compile_filter(filter, state)
    {joins, condition, state}
  end

  defp optimize_filter(nil), do: nil

  defp optimize_filter(%{group: operator, conditions: conditions}) do
    conditions =
      conditions
      |> Enum.map(&optimize_filter/1)
      |> Enum.flat_map(fn
        %{group: ^operator, conditions: nested} -> nested
        condition -> [condition]
      end)
      |> Enum.uniq_by(&filter_identity/1)
      |> then(&if(operator == "or", do: merge_or_equalities(&1), else: optimize_and(&1)))

    case conditions do
      [condition] -> condition
      _ -> %{group: operator, conditions: conditions}
    end
  end

  defp optimize_filter(condition), do: condition

  defp filter_identity(%{group: operator, conditions: conditions}),
    do: {:group, operator, Enum.map(conditions, &filter_identity/1)}

  defp filter_identity(%{field: field, operator: operator, value: value}),
    do: {:condition, field.id, operator, value}

  defp merge_or_equalities(conditions) do
    {mergeable, other} =
      Enum.split_with(conditions, fn
        %{field: field, operator: "equals"} -> scalar_join_field?(field) or option_cell?(field)
        _ -> false
      end)

    merged =
      mergeable
      |> Enum.group_by(& &1.field.id)
      |> Enum.map(fn
        {_field_id, [condition]} ->
          condition

        {_field_id, grouped} ->
          first = hd(grouped)
          %{first | operator: "in", value: grouped |> Enum.map(& &1.value) |> Enum.uniq()}
      end)

    other ++ merged
  end

  defp optimize_and(conditions) do
    by_field =
      conditions
      |> Enum.filter(&match?(%{field: %Field{}}, &1))
      |> Enum.group_by(& &1.field.id)

    Enum.reject(conditions, fn
      %{field: field, operator: "is_not_empty"} ->
        Enum.any?(Map.fetch!(by_field, field.id), &requires_present_value?/1)

      %{field: field, operator: operator, value: value}
      when operator in ["greater_than_or_equal", "less_than_or_equal"] ->
        redundant_with_between?(Map.fetch!(by_field, field.id), operator, value)

      _ ->
        false
    end)
  end

  defp requires_present_value?(%{operator: operator}),
    do: operator not in ["is_empty", "is_not_empty", "not_equals", "not_in"]

  defp redundant_with_between?(conditions, "greater_than_or_equal", value),
    do: Enum.any?(conditions, &match?(%{operator: "between", value: [^value, _]}, &1))

  defp redundant_with_between?(conditions, "less_than_or_equal", value),
    do: Enum.any?(conditions, &match?(%{operator: "between", value: [_, ^value]}, &1))

  # Every value is the row's own (`table_rows`): no joins.
  defp compile_filter_joins(_filter, _workspace_param, _table_param, state), do: {[], state}

  defp scalar_join_field?(%Field{type: type}) do
    type in [:number, :datetime, :unique_id]
  end

  defp option_cell?(%Field{type: type}), do: type in [:select, :status]

  defp compile_filter(nil, state), do: {"", state}

  defp compile_filter(%{group: operator, conditions: conditions}, state) do
    {parts, state} = Enum.map_reduce(conditions, state, &compile_filter/2)
    {"(" <> Enum.join(parts, " #{String.upcase(operator)} ") <> ")", state}
  end

  defp compile_filter(%{field: field, operator: operator, value: value}, state) do
    case field_kind(field) do
      :text when field.type == :text ->
        compile_text_value_filter(field, operator, value, state)

      :boolean ->
        compile_boolean_filter(field, operator, value, state)

      _kind when field.type in [:select, :status, :multi_select, :person, :file] ->
        compile_cell_filter(field, operator, value, state)

      :relation ->
        compile_collection_filter(field, :relation, operator, value, state)

      kind ->
        {expression, type, state} = scalar_expression(field, kind, :filter, state)
        compile_scalar_filter(expression, type, operator, value, state)
    end
  end

  defp compile_scalar_filter(expression, _type, "is_empty", _value, state),
    do: {"#{expression} IS NULL", state}

  defp compile_scalar_filter(expression, _type, "is_not_empty", _value, state),
    do: {"#{expression} IS NOT NULL", state}

  defp compile_scalar_filter(expression, :text, operator, value, state)
       when operator in ["equals", "not_equals", "contains", "starts_with"] do
    parameter_value =
      if operator in ["contains", "starts_with"], do: escape_like(value), else: value

    {parameter, state} = add_param(state, parameter_value)

    sql =
      case operator do
        "equals" -> "lower(#{expression}) = lower(#{parameter})"
        "not_equals" -> "lower(#{expression}) IS DISTINCT FROM lower(#{parameter})"
        "contains" -> "lower(#{expression}) LIKE '%' || lower(#{parameter}) || '%' ESCAPE '\\'"
        "starts_with" -> "lower(#{expression}) LIKE lower(#{parameter}) || '%' ESCAPE '\\'"
      end

    {sql, state}
  end

  defp compile_scalar_filter(expression, type, "between", [lower, upper], state) do
    {lower_param, state} = add_param(state, lower)
    {upper_param, state} = add_param(state, upper)

    {
      "#{expression} BETWEEN #{cast_param(lower_param, type)} AND #{cast_param(upper_param, type)}",
      state
    }
  end

  defp compile_scalar_filter(expression, type, operator, value, state)
       when operator in [
              "equals",
              "not_equals",
              "greater_than",
              "greater_than_or_equal",
              "less_than",
              "less_than_or_equal"
            ] do
    {parameter, state} = add_param(state, value)
    parameter = cast_param(parameter, type)

    sql_operator =
      %{
        "equals" => "=",
        "not_equals" => "IS DISTINCT FROM",
        "greater_than" => ">",
        "greater_than_or_equal" => ">=",
        "less_than" => "<",
        "less_than_or_equal" => "<="
      }
      |> Map.fetch!(operator)

    {"#{expression} #{sql_operator} #{parameter}", state}
  end

  defp compile_scalar_filter(expression, type, operator, values, state)
       when operator in ["in", "not_in"] do
    {parameters, state} =
      Enum.map_reduce(values, state, fn value, current ->
        {parameter, current} = add_param(current, value)
        {cast_param(parameter, type), current}
      end)

    keyword = if operator == "in", do: "IN", else: "NOT IN"
    {"#{expression} #{keyword} (#{Enum.join(parameters, ", ")})", state}
  end

  defp compile_text_value_filter(field, operator, value, state) do
    {field_param, state} = add_param(state, field.id)
    text = "(row.cell_values ->> #{field_param}::text)"

    case operator do
      "is_empty" ->
        {"#{text} IS NULL", state}

      "is_not_empty" ->
        {"#{text} IS NOT NULL", state}

      operator when operator in ["equals", "not_equals", "contains", "starts_with"] ->
        parameter_value =
          if operator in ["contains", "starts_with"], do: escape_like(value), else: value

        {parameter, state} = add_param(state, parameter_value)

        predicate =
          case operator do
            "equals" -> "lower(#{text}) = lower(#{parameter})"
            "not_equals" -> "lower(#{text}) IS DISTINCT FROM lower(#{parameter})"
            "contains" -> "lower(#{text}) LIKE '%' || lower(#{parameter}) || '%' ESCAPE '\\'"
            "starts_with" -> "lower(#{text}) LIKE lower(#{parameter}) || '%' ESCAPE '\\'"
          end

        {predicate, state}
    end
  end

  defp escape_like(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  # Relations are cells: lists of row ids, matched as the other list cells are.
  defp compile_collection_filter(field, :relation, operator, value, state),
    do: compile_cell_filter(field, operator, value, state)

  defp uuid_parameter_list(values, state) do
    {parameters, state} =
      Enum.map_reduce(values, state, fn value, current ->
        {parameter, current} = add_param(current, value)
        {"#{parameter}::text::uuid", current}
      end)

    {Enum.join(parameters, ", "), state}
  end

  # Checkboxes are strictly two-state (true / false); an absent cell is false.
  defp compile_boolean_filter(field, operator, value, state) do
    want_true =
      (operator == "equals" and value == true) or (operator == "not_equals" and value == false)

    {predicate, state} = cell_containment(field, "equals", true, "row.cell_values", state)
    {if(want_true, do: predicate, else: "NOT (#{predicate})"), state}
  end

  # Select, status, multi-select and person cells: a containment (`@>`) match on
  # the row's cells, served by their GIN index. As with the scalar filters, `not_equals` and
  # `is_empty` match empty cells; `not_in` does not.
  defp compile_cell_filter(field, operator, value, state) do
    case operator do
      operator when operator in ["is_empty", "is_not_empty"] ->
        {field_param, state} = add_param(state, field.id)
        present = "row.cell_values ? #{field_param}::text"
        {if(operator == "is_empty", do: "NOT #{present}", else: present), state}

      "not_equals" ->
        {predicate, state} = cell_containment(field, "equals", value, "row.cell_values", state)
        {"NOT (#{predicate})", state}

      "not_in" ->
        {field_param, state} = add_param(state, field.id)
        {predicate, state} = cell_containment(field, "in", value, "row.cell_values", state)
        {"row.cell_values ? #{field_param}::text AND NOT (#{predicate})", state}

      operator ->
        cell_containment(field, operator, value, "row.cell_values", state)
    end
  end

  # Containment documents for a positive cell condition on `column`.
  defp cell_containment(field, operator, value, column, state) do
    documents =
      case operator do
        "equals" -> [%{field.id => value}]
        "in" -> Enum.map(value, &%{field.id => &1})
        "contains" -> [%{field.id => [value]}]
        "contains_any" -> Enum.map(value, &%{field.id => [&1]})
        "contains_all" -> [%{field.id => value}]
      end

    {parts, state} =
      Enum.map_reduce(documents, state, fn document, current ->
        {parameter, current} = add_param(current, document)
        {"#{column} @> #{parameter}::jsonb", current}
      end)

    # Parenthesized: the condition sits among others.
    {"(" <> Enum.join(parts, " OR ") <> ")", state}
  end

  defp order_expression(
         %Field{id: field_id} = field,
         index,
         %{filter_bindings: bindings} = state
       )
       when is_map_key(bindings, field_id) do
    binding = Map.fetch!(bindings, field_id)

    case binding.order_expression do
      nil -> order_expression_unbound(field, index, state)
      expression -> {expression, binding.type, [], state}
    end
  end

  defp order_expression(field, index, state),
    do: order_expression_unbound(field, index, state)

  defp order_expression_unbound(%Field{type: :title}, _index, state),
    do: {"(left(lower(NULLIF(row.title, '')), 200) COLLATE \"en-x-icu\")", :text, [], state}

  defp order_expression_unbound(%Field{type: :created_time}, _index, state),
    do: {"row.created_at", :datetime, [], state}

  defp order_expression_unbound(%Field{type: :created_by}, _index, state),
    do: {"row.created_by", :uuid, [], state}

  defp order_expression_unbound(%Field{type: :last_edited_time}, _index, state),
    do: {"row.updated_at", :datetime, [], state}

  defp order_expression_unbound(%Field{type: :unique_id}, _index, state),
    do: {"row.number", :integer, [], state}

  defp order_expression_unbound(%Field{} = field, index, state) do
    {field_param, state} = add_param(state, field.id)
    cell = "row.cell_values -> #{field_param}::text"

    case field_kind(field) do
      :text ->
        {"(left(lower(#{cell} #>> '{}'), 200) COLLATE \"en-x-icu\")", :text, [], state}

      :number ->
        {"(#{cell} #>> '{}')::numeric", :number, [], state}

      :boolean ->
        {"coalesce((#{cell} #>> '{}')::boolean, false)", :boolean, [], state}

      :datetime ->
        {"table_cell_datetime(#{cell})", :datetime, [], state}

      :option ->
        option_alias = "order_option_#{index}"

        join =
          "LEFT JOIN table_field_options AS #{option_alias} ON #{option_alias}.id = (#{cell} #>> '{}')::uuid"

        # An option by its whole rank, as the index and the browser's copy sort it.
        {"(lower(#{option_alias}.rank) COLLATE \"en-x-icu\")", :text, [join], state}
    end
  end

  defp scalar_expression(
         %Field{id: field_id},
         _kind,
         :filter,
         %{filter_bindings: bindings} = state
       )
       when is_map_key(bindings, field_id) do
    binding = Map.fetch!(bindings, field_id)
    {binding.filter_expression, binding.type, state}
  end

  defp scalar_expression(%Field{type: :title}, _kind, _purpose, state),
    do: {"NULLIF(row.title, '')", :text, state}

  defp scalar_expression(%Field{type: :created_time}, _kind, _purpose, state),
    do: {"row.created_at", :datetime, state}

  defp scalar_expression(%Field{type: :created_by}, _kind, _purpose, state),
    do: {"row.created_by", :uuid, state}

  defp scalar_expression(%Field{type: :last_edited_time}, _kind, _purpose, state),
    do: {"row.updated_at", :datetime, state}

  defp scalar_expression(%Field{type: :unique_id}, _kind, _purpose, state),
    do: {"row.number", :integer, state}

  defp scalar_expression(%Field{} = field, kind, purpose, state) do
    {field_param, state} = add_param(state, field.id)
    cell = "row.cell_values -> #{field_param}::text"

    case {kind, purpose} do
      {:text, _} ->
        {"(#{cell} #>> '{}')", :text, state}

      {:number, _} ->
        {"(#{cell} #>> '{}')::numeric", :number, state}

      {:boolean, _} ->
        {"coalesce((#{cell} #>> '{}')::boolean, false)", :boolean, state}

      {:datetime, _} ->
        {"table_cell_datetime(#{cell})", :datetime, state}

      {:option, :filter} ->
        {"(#{cell} #>> '{}')::uuid", :uuid, state}

      {:option, :order} ->
        {"(SELECT option.rank FROM table_field_options AS option WHERE option.id = (#{cell} #>> '{}')::uuid)",
         :text, state}
    end
  end

  defp normalize_filter(value, _fields, _depth) when value in [nil, %{}], do: {nil, 0}

  defp normalize_filter(%{"operator" => operator, "conditions" => conditions}, fields, depth)
       when operator in ["and", "or"] and is_list(conditions) do
    if depth > @max_filter_depth,
      do: raise(ArgumentError, "filter nesting may not exceed #{@max_filter_depth} levels")

    if conditions == [], do: raise(ArgumentError, "filter groups may not be empty")

    {normalized, count} =
      Enum.map_reduce(conditions, 0, fn condition, total ->
        {item, item_count} = normalize_filter(condition, fields, depth + 1)
        {item, total + item_count}
      end)

    {%{group: operator, conditions: normalized}, count}
  end

  defp normalize_filter(
         %{"fieldId" => field_id, "operator" => operator} = condition,
         fields,
         _depth
       ) do
    field = queryable_field!(fields, field_id, "filter")
    kind = field_kind(field)
    validate_filter_operator!(kind, operator)
    value = normalize_filter_value(kind, operator, Map.get(condition, "value"))
    if field.type == :unique_id, do: validate_whole_numbers!(value)
    {%{field: field, operator: operator, value: value}, 1}
  end

  defp normalize_filter(_value, _fields, _depth), do: raise(ArgumentError, "invalid filter")

  defp queryable_field!(fields, field_id, purpose) do
    case Map.get(fields, field_id) do
      nil ->
        raise ArgumentError, "unknown #{purpose} field #{field_id}"

      {:computed, _field} ->
        raise ArgumentError,
              "rollup #{field_id} is computed when rows are read; only stored rollups can #{purpose} rows"

      field ->
        field
    end
  end

  # Unique IDs are compared as bigint in SQL.
  defp validate_whole_numbers!(nil), do: :ok

  defp validate_whole_numbers!(values) when is_list(values),
    do: Enum.each(values, &validate_whole_numbers!/1)

  defp validate_whole_numbers!(value) do
    unless match?({_integer, ""}, Integer.parse(value)),
      do: raise(ArgumentError, "unique ID filters require whole numbers")
  end

  defp normalize_order(value, _fields) when value in [nil, []], do: []

  defp normalize_order(value, fields) when is_list(value) do
    if length(value) > @max_order_fields,
      do: raise(ArgumentError, "orderBy may contain at most #{@max_order_fields} fields")

    normalized =
      Enum.map(value, fn
        %{"fieldId" => field_id} = order ->
          field = queryable_field!(fields, field_id, "order")

          if field_kind(field) in [:multi_select, :person, :file, :relation],
            do: raise(ArgumentError, "field #{field_id} does not support ordering")

          direction = Map.get(order, "direction", "asc")
          nulls = Map.get(order, "nulls", "last")
          if direction not in ["asc", "desc"], do: raise(ArgumentError, "invalid order direction")
          if nulls not in ["first", "last"], do: raise(ArgumentError, "invalid null ordering")
          %{field: field, direction: direction, nulls: nulls}

        _ ->
          raise ArgumentError, "invalid orderBy entry"
      end)

    ids = Enum.map(normalized, & &1.field.id)

    if length(ids) != length(Enum.uniq(ids)),
      do: raise(ArgumentError, "orderBy fields must be unique")

    normalized
  end

  defp normalize_order(_value, _fields), do: raise(ArgumentError, "orderBy must be an array")

  defp validate_filter_operator!(kind, operator) do
    allowed =
      case kind do
        :text -> @text_operators
        :number -> @ordered_operators
        :datetime -> @ordered_operators
        :boolean -> @boolean_operators
        :option -> @option_operators
        :multi_select -> @collection_operators
        :person -> @collection_operators
        :file -> @collection_operators
        :relation -> @collection_operators
        :rollup_number -> @ordered_operators
        :rollup_datetime -> @ordered_operators
        :rollup_text -> @text_operators
      end

    if operator not in allowed,
      do: raise(ArgumentError, "operator #{operator} is not valid for this field")
  end

  defp normalize_filter_value(_kind, operator, _value)
       when operator in ["is_empty", "is_not_empty"],
       do: nil

  defp normalize_filter_value(:text, _operator, value) when is_binary(value) do
    if String.length(value) > 1_000, do: raise(ArgumentError, "filter text is too long")
    value
  end

  defp normalize_filter_value(kind, "between", [lower, upper])
       when kind in [:number, :datetime, :rollup_number, :rollup_datetime] do
    [normalize_scalar(kind, lower), normalize_scalar(kind, upper)]
  end

  defp normalize_filter_value(:boolean, operator, value)
       when operator in ["equals", "not_equals"] and is_boolean(value),
       do: value

  defp normalize_filter_value(kind, operator, values)
       when kind == :option and operator in ["in", "not_in"] and is_list(values),
       do: normalize_uuid_list(values)

  defp normalize_filter_value(kind, operator, values)
       when kind in [:multi_select, :person, :file, :relation] and
              operator in ["contains_any", "contains_all"] and is_list(values),
       do: normalize_uuid_list(values)

  defp normalize_filter_value(kind, "contains", value)
       when kind in [:multi_select, :person, :file, :relation],
       do: normalize_uuid(value)

  defp normalize_filter_value(:option, operator, value)
       when operator in ["equals", "not_equals"],
       do: normalize_uuid(value)

  defp normalize_filter_value(kind, _operator, value), do: normalize_scalar(kind, value)

  defp normalize_scalar(kind, value) when kind in [:number, :rollup_number] do
    case Decimal.cast(value) do
      {:ok, decimal} -> Decimal.to_string(decimal)
      :error -> raise ArgumentError, "numeric filter value is invalid"
    end
  end

  defp normalize_scalar(kind, value)
       when kind in [:datetime, :rollup_datetime] and is_integer(value) do
    if value >= CellValue.min_epoch_ms() and value <= CellValue.max_epoch_ms() do
      value |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    else
      raise ArgumentError, "datetime filter value is invalid"
    end
  end

  defp normalize_scalar(kind, value)
       when kind in [:datetime, :rollup_datetime] and is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        DateTime.to_iso8601(datetime)

      _ ->
        case Date.from_iso8601(value) do
          {:ok, date} -> Date.to_iso8601(date)
          _ -> raise ArgumentError, "datetime filter value is invalid"
        end
    end
  end

  defp normalize_scalar(:boolean, value) when is_boolean(value), do: value
  defp normalize_scalar(:text, value) when is_binary(value), do: value
  defp normalize_scalar(:rollup_text, value) when is_binary(value), do: value
  defp normalize_scalar(_kind, _value), do: raise(ArgumentError, "filter value is invalid")

  defp normalize_uuid_list(values) when length(values) in 1..100,
    do: values |> Enum.map(&normalize_uuid/1) |> Enum.uniq()

  defp normalize_uuid_list(_values),
    do: raise(ArgumentError, "filter list must contain 1 to 100 IDs")

  defp normalize_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> raise ArgumentError, "filter value must be a UUID"
    end
  end

  def field_kind(%Field{type: type}) when type in [:title, :text], do: :text
  def field_kind(%Field{type: type}) when type in [:number, :unique_id], do: :number
  def field_kind(%Field{type: :boolean}), do: :boolean

  def field_kind(%Field{type: type}) when type in [:datetime, :created_time, :last_edited_time],
    do: :datetime

  def field_kind(%Field{type: type}) when type in [:select, :status, :created_by], do: :option
  def field_kind(%Field{type: :multi_select}), do: :multi_select
  def field_kind(%Field{type: :person}), do: :person
  def field_kind(%Field{type: :file}), do: :file
  def field_kind(%Field{type: :relation}), do: :relation

  def field_kind(%Field{type: :rollup, config: %{"aggregation" => aggregation}})
      when aggregation in ~w(count count_values count_unique count_empty count_not_empty percent_empty percent_not_empty sum avg median min max range),
      do: :rollup_number

  def field_kind(%Field{type: :rollup, config: %{"aggregation" => aggregation}})
      when aggregation in ~w(earliest latest date_range),
      do: :rollup_datetime

  def field_kind(%Field{type: :rollup}), do: :rollup_text

  defp normalize_limit(nil), do: @default_limit
  defp normalize_limit(value) when is_integer(value) and value in 1..@max_limit, do: value

  defp normalize_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed in 1..@max_limit -> parsed
      _ -> raise ArgumentError, "limit must be between 1 and #{@max_limit}"
    end
  end

  defp normalize_limit(_value),
    do: raise(ArgumentError, "limit must be between 1 and #{@max_limit}")

  defp normalize_row_ids(nil), do: nil

  defp normalize_row_ids(values) when is_list(values) and length(values) in 1..@max_limit,
    do: values |> Enum.map(&normalize_uuid/1) |> Enum.uniq()

  defp normalize_row_ids(values) when is_list(values),
    do: raise(ArgumentError, "rowIds must contain 1 to #{@max_limit} IDs")

  defp normalize_row_ids(_value), do: raise(ArgumentError, "rowIds must be an array")

  defp live_fields(workspace_id, table_id),
    do: Backend.Tables.table_fields(workspace_id, table_id)

  @doc """
  What a view shows before its reader changes anything: its locked filter (`filter`, which
  holds for every reader) and its default one (`defaultFilter`, which readers may remove).
  """
  def view_filter(nil), do: %{}

  def view_filter(view) do
    case Enum.reject(
           [view.properties["filter"], view.properties["defaultFilter"]],
           &(&1 in [nil, %{}])
         ) do
      [] -> %{}
      [filter] -> filter
      filters -> %{"operator" => "and", "conditions" => filters}
    end
  end

  defp view_property(nil, _key, default), do: default
  defp view_property(view, key, default), do: Map.get(view.properties, key, default)

  defp fingerprint(table_id, view_id, normalized) do
    public = %{
      tableId: table_id,
      viewId: view_id,
      rowIds: normalized.row_ids,
      filter: public_filter(normalized.filter),
      orderBy: Enum.map(normalized.order_by, &public_order/1)
    }

    :crypto.hash(:sha256, Jason.encode!(public)) |> Base.url_encode64(padding: false)
  end

  defp encode_cursor(fingerprint, keys) do
    payload = Jason.encode!(%{"fingerprint" => fingerprint, "keys" => keys})
    # Signed at one fixed time: the same keys give the same cursor, so a page run again with
    # the same end has the same result.
    Phoenix.Token.sign(BackendWeb.Endpoint, @cursor_salt, payload, signed_at: 0)
  end

  defp decode_cursor(nil, _fingerprint), do: nil
  defp decode_cursor("", _fingerprint), do: nil

  # Cursors don't expire, as Convex's don't: a live page keeps its range however long it's open.
  defp decode_cursor(cursor, fingerprint) when is_binary(cursor) do
    with {:ok, payload} <-
           Phoenix.Token.verify(BackendWeb.Endpoint, @cursor_salt, cursor, max_age: :infinity),
         {:ok, %{"fingerprint" => ^fingerprint, "keys" => keys}} when is_list(keys) <-
           Jason.decode(payload) do
      keys
    else
      _ -> raise ArgumentError, "cursor is invalid or does not belong to this query"
    end
  end

  defp decode_cursor(_cursor, _fingerprint), do: raise(ArgumentError, "cursor is invalid")

  @doc "A normalized filter as requests give it."
  def public_filter(nil), do: nil

  def public_filter(%{group: operator, conditions: conditions}),
    do: %{"operator" => operator, "conditions" => Enum.map(conditions, &public_filter/1)}

  def public_filter(%{field: field, operator: operator, value: value}),
    do: %{"fieldId" => field.id, "operator" => operator, "value" => value}

  @doc "A normalized order as requests give it."
  def public_order(order),
    do: %{"fieldId" => order.field.id, "direction" => order.direction, "nulls" => order.nulls}

  # Uuid keys (Created by) come from Postgres as 16-byte binaries, which JSON cannot encode.
  defp cursor_keys(values, orders) do
    Enum.zip_with(values, orders, fn
      <<_::binary-16>> = value, %{type: :uuid} -> Ecto.UUID.load!(value)
      value, _order -> cursor_value(value)
    end)
  end

  defp cursor_value(%Decimal{} = value), do: Decimal.to_string(value)
  defp cursor_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp cursor_value(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp cursor_value(%Date{} = value), do: Date.to_iso8601(value)
  defp cursor_value(value) when is_integer(value), do: Integer.to_string(value)
  defp cursor_value(value), do: value

  defp cast_param(parameter, :uuid), do: "#{parameter}::text::uuid"
  defp cast_param(parameter, :number), do: "#{parameter}::text::numeric"
  defp cast_param(parameter, :integer), do: "#{parameter}::text::bigint"
  defp cast_param(parameter, :datetime), do: "#{parameter}::text::timestamp"
  defp cast_param(parameter, :boolean), do: "#{parameter}::boolean"
  defp cast_param(parameter, :text), do: parameter

  defp add_param(state, value) do
    params = state.params ++ [value]
    {"$#{length(params)}", %{state | params: params}}
  end

  # Whether the view has rows put in place by hand: once per read (`Backend.Tables.ReadCache`).
  defp manually_ordered?(view),
    do:
      Backend.Tables.ReadCache.fetch({:view_positions, view.id}, fn ->
        table_id = view.properties["tableBlockId"]

        is_binary(table_id) and
          Repo.exists?(
            from row in Row,
              where:
                row.table_id == ^table_id and row.positions != ^%{} and
                  fragment("? \\? ?", row.positions, ^view.id)
          )
      end)

  defp shown_without_check?(state, row),
    do: (not row.restricted and state.inherited_access) or is_nil(state.user)

  @doc """
  The live rows `row_ids` of a table: what reading them returns. Their cells are decoded as
  `Backend.Tables.RowValues` reads them (decimals exact), and their pages (`Row.page`) aren't
  loaded: `with_pages/1`.
  """
  def load_rows(_workspace_id, _table_id, []), do: []

  def load_rows(workspace_id, table_id, row_ids) do
    Repo.all(
      from row in Row,
        where:
          row.workspace_id == ^workspace_id and row.table_id == ^table_id and
            row.id in ^row_ids and row.alive == true,
        select: %{
          row
          | cell_values: fragment("?::text", row.cell_values),
            cell_edits: fragment("?::text", row.cell_edits)
        }
    )
    |> Enum.map(fn row ->
      %{
        row
        | cell_values: RowValues.decode_json(row.cell_values),
          cell_edits: Jason.decode!(row.cell_edits)
      }
    end)
  end

  @doc "`rows` with their pages (`Row.page`), leaving `page: nil` for pageless rows."
  def with_pages([]), do: []

  def with_pages(rows) do
    missing = for %Row{page: nil, id: id} <- rows, do: id

    pages =
      if missing == [],
        do: %{},
        else: Repo.all(from page in Block, where: page.id in ^missing) |> Map.new(&{&1.id, &1})

    for row <- rows, do: %{row | page: row.page || pages[row.id]}
  end
end
