defmodule Backend.Search.Postgres do
  @moduledoc """
  Postgres-native search backend (`search_documents` table with weighted `tsvector` + GIN,
  `pg_trgm` title matching, post-auth `ts_headline` snippets, and structural permission
  pre-filtering).
  """

  @behaviour Backend.Search.Backend

  import Ecto.Query

  alias Backend.Repo
  alias Backend.Search.Document

  @highlight_start "\u0002"
  @highlight_end "\u0003"
  @title_headline_opts "StartSel=#{@highlight_start}, StopSel=#{@highlight_end}, HighlightAll=true"
  @body_headline_opts "StartSel=#{@highlight_start}, StopSel=#{@highlight_end}, MaxFragments=2, MaxWords=20, MinWords=8, FragmentDelimiter= … "
  @max_query_chars 200
  @max_query_lexemes 12

  @impl true
  def name, do: "postgres"

  @impl true
  def ensure_ready, do: :ok

  @impl true
  def upsert(_workspace_id, []), do: :ok

  def upsert(_workspace_id, docs) when is_list(docs) do
    docs
    |> Enum.chunk_every(200)
    |> Enum.each(fn chunk ->
      Repo.insert_all(
        Document,
        chunk,
        on_conflict:
          {:replace,
           [
             :space_id,
             :resource_id,
             :permission_root_id,
             :app_ancestor_id,
             :ancestor_ids,
             :kind,
             :entity_id,
             :title,
             :body,
             :content_hash,
             :metadata,
             :doc_updated_at,
             :updated_at
           ]},
        conflict_target: [:id]
      )
    end)

    :ok
  end

  @impl true
  def delete(_workspace_id, []), do: :ok

  def delete(workspace_id, doc_ids) when is_list(doc_ids) do
    doc_ids
    |> Enum.chunk_every(500)
    |> Enum.each(fn chunk ->
      Document
      |> where([d], d.workspace_id == ^workspace_id and d.id in ^chunk)
      |> Repo.delete_all()
    end)

    :ok
  end

  @impl true
  def delete_workspace(workspace_id) do
    Document
    |> where([d], d.workspace_id == ^workspace_id)
    |> Repo.delete_all()

    :ok
  end

  @impl true
  def delete_older_than(workspace_id, %DateTime{} = cutoff) do
    Document
    |> where([d], d.workspace_id == ^workspace_id and d.updated_at < ^cutoff)
    |> Repo.delete_all()

    :ok
  end

  @impl true
  def search(workspace_id, raw_query, scope, opts \\ []) do
    query_str = raw_query |> to_string() |> String.trim() |> String.slice(0, @max_query_chars)
    limit = Keyword.get(opts, :limit, 40)
    offset = Keyword.get(opts, :offset, 0)
    kinds = Keyword.get(opts, :kinds)
    space_id = Keyword.get(opts, :space_id)

    if query_str == "" or scope.empty? do
      {:ok, []}
    else
      tsquery = build_prefix_tsquery(query_str)
      use_trgm_title? = String.length(query_str) >= 3
      like_pattern = "%#{escape_like(query_str)}%"
      prefix_pattern = "#{escape_like(query_str)}%"
      perm_filter = permission_filter_dynamic(scope)

      base =
        from(d in Document,
          where: d.workspace_id == ^workspace_id,
          where: ^perm_filter
        )
        |> maybe_filter_kinds(kinds)
        |> maybe_filter_space(space_id)

      rows =
        cond do
          tsquery != "" ->
            match_filter =
              if use_trgm_title? do
                dynamic(
                  [d],
                  fragment("search_tsv @@ to_tsquery('simple', ?)", ^tsquery) or
                    ilike(d.title, ^like_pattern)
                )
              else
                dynamic([d], fragment("search_tsv @@ to_tsquery('simple', ?)", ^tsquery))
              end

            from(d in base,
              where: ^match_filter,
              order_by: [
                desc:
                  fragment(
                    """
                    (CASE WHEN lower(?) = lower(?) THEN 10.0
                          WHEN lower(?) LIKE lower(?) THEN 4.0
                          WHEN ? ILIKE ? THEN 1.5
                          ELSE 0.0 END)
                    + COALESCE(ts_rank_cd(search_tsv, to_tsquery('simple', ?)), 0.0)
                    """,
                    d.title,
                    ^query_str,
                    d.title,
                    ^prefix_pattern,
                    d.title,
                    ^like_pattern,
                    ^tsquery
                  ),
                desc: d.doc_updated_at
              ],
              offset: ^offset,
              limit: ^limit,
              select: %{
                id: d.id,
                kind: d.kind,
                entity_id: d.entity_id,
                resource_id: d.resource_id,
                space_id: d.space_id,
                title: d.title,
                metadata: d.metadata,
                doc_updated_at: d.doc_updated_at,
                score:
                  fragment(
                    """
                    (CASE WHEN lower(?) = lower(?) THEN 10.0
                          WHEN lower(?) LIKE lower(?) THEN 4.0
                          WHEN ? ILIKE ? THEN 1.5
                          ELSE 0.0 END)
                    + COALESCE(ts_rank_cd(search_tsv, to_tsquery('simple', ?)), 0.0)
                    """,
                    d.title,
                    ^query_str,
                    d.title,
                    ^prefix_pattern,
                    d.title,
                    ^like_pattern,
                    ^tsquery
                  )
              }
            )
            |> Repo.all()

          use_trgm_title? ->
            # Non-alphanumeric query >= 3 chars: use the trigram GIN index on `title` only (never full-scan `body`).
            from(d in base,
              where: ilike(d.title, ^like_pattern),
              order_by: [
                desc:
                  fragment(
                    "CASE WHEN lower(?) = lower(?) THEN 3.0 WHEN lower(?) LIKE lower(?) THEN 2.0 ELSE 1.0 END",
                    d.title,
                    ^query_str,
                    d.title,
                    ^prefix_pattern
                  ),
                desc: d.doc_updated_at
              ],
              offset: ^offset,
              limit: ^limit,
              select: %{
                id: d.id,
                kind: d.kind,
                entity_id: d.entity_id,
                resource_id: d.resource_id,
                space_id: d.space_id,
                title: d.title,
                metadata: d.metadata,
                doc_updated_at: d.doc_updated_at,
                score: 1.0
              }
            )
            |> Repo.all()

          true ->
            []
        end

      hits =
        Enum.map(rows, fn row ->
          %{
            id: row.id,
            kind: row.kind,
            entity_id: row.entity_id,
            resource_id: row.resource_id,
            space_id: row.space_id,
            title: row.title,
            title_highlight: row.title,
            snippet: "",
            metadata: row.metadata || %{},
            doc_updated_at: row.doc_updated_at,
            score: to_float(row.score)
          }
        end)

      {:ok, hits}
    end
  end

  @impl true
  def highlight_hits(_workspace_id, _raw_query, []), do: []

  def highlight_hits(workspace_id, raw_query, hits) when is_list(hits) do
    query_str = raw_query |> to_string() |> String.trim() |> String.slice(0, @max_query_chars)
    tsquery = build_prefix_tsquery(query_str)
    ids = Enum.map(hits, & &1.id)

    highlights_by_id =
      if tsquery != "" do
        from(d in Document,
          where: d.workspace_id == ^workspace_id and d.id in ^ids,
          select: {
            d.id,
            fragment(
              "CASE WHEN ? = '' THEN '' ELSE ts_headline('simple', ?, to_tsquery('simple', ?), ?) END",
              d.title,
              d.title,
              ^tsquery,
              ^@title_headline_opts
            ),
            fragment(
              "CASE WHEN ? = '' THEN '' ELSE ts_headline('simple', ?, to_tsquery('simple', ?), ?) END",
              d.body,
              d.body,
              ^tsquery,
              ^@body_headline_opts
            )
          }
        )
        |> Repo.all()
        |> Map.new(fn {id, th, sn} -> {id, {th, sn}} end)
      else
        from(d in Document,
          where: d.workspace_id == ^workspace_id and d.id in ^ids,
          select: {d.id, d.title, fragment("left(?, 180)", d.body)}
        )
        |> Repo.all()
        |> Map.new(fn {id, th, sn} -> {id, {th, sn}} end)
      end

    Enum.map(hits, fn hit ->
      case Map.get(highlights_by_id, hit.id) do
        {title_hl, snippet} ->
          %{
            hit
            | title_highlight: normalize_highlight(title_hl, hit.title),
              snippet: normalize_snippet(snippet)
          }

        nil ->
          hit
      end
    end)
  end

  @doc """
  Builds a Postgres `simple` `tsquery` string using Postgres's own `to_tsvector('simple', ...)`
  lexer so emails (`alice@example.com`), filenames (`report.pdf`), and URLs tokenize identically
  to `search_documents.search_tsv`. Prefix matching (`:*`) is applied only to lexemes of length
  >= 2 to avoid single-character full-index scans.
  """
  def build_prefix_tsquery(query) when is_binary(query) do
    trimmed = query |> String.trim() |> String.slice(0, @max_query_chars)

    if trimmed == "" do
      ""
    else
      case Repo.query("SELECT tsvector_to_array(to_tsvector('simple', $1))", [trimmed]) do
        {:ok, %{rows: [[lexemes]]}} when is_list(lexemes) ->
          lexemes
          |> Enum.reject(&(&1 == ""))
          |> Enum.take(@max_query_lexemes)
          |> Enum.map(fn lex ->
            escaped = lex |> String.replace("\\", "\\\\") |> String.replace("'", "''")
            if String.length(lex) >= 2, do: "'#{escaped}':*", else: "'#{escaped}'"
          end)
          |> Enum.join(" & ")

        _ ->
          ""
      end
    end
  end

  defp permission_filter_dynamic(scope) do
    clauses =
      []
      |> maybe_add_clause(scope.owner_space_ids != [], fn ->
        dynamic([d], d.space_id in ^scope.owner_space_ids)
      end)
      |> maybe_add_clause(scope.edit_space_ids != [], fn ->
        dynamic([d], d.space_id in ^scope.edit_space_ids and is_nil(d.permission_root_id))
      end)
      |> maybe_add_clause(scope.shared_space_ids != [], fn ->
        dynamic(
          [d],
          d.space_id in ^scope.shared_space_ids and is_nil(d.permission_root_id) and
            is_nil(d.app_ancestor_id)
        )
      end)
      |> maybe_add_clause(scope.edit_subtree_ids != [], fn ->
        dynamic(
          [d],
          fragment(
            "? && ?",
            d.ancestor_ids,
            type(^scope.edit_subtree_ids, {:array, :binary_id})
          )
        )
      end)
      |> maybe_add_clause(scope.granted_subtree_ids != [], fn ->
        dynamic(
          [d],
          is_nil(d.app_ancestor_id) and
            fragment(
              "? && ?",
              d.ancestor_ids,
              type(^scope.granted_subtree_ids, {:array, :binary_id})
            )
        )
      end)
      |> maybe_add_clause(scope.granted_app_subtree_ids != [], fn ->
        dynamic(
          [d],
          fragment(
            "? && ?",
            d.ancestor_ids,
            type(^scope.granted_app_subtree_ids, {:array, :binary_id})
          )
        )
      end)
      |> maybe_add_clause(scope.granted_exact_ids != [], fn ->
        dynamic([d], d.resource_id in ^scope.granted_exact_ids)
      end)

    case clauses do
      [] -> dynamic([_d], false)
      [single] -> single
      [first | rest] -> Enum.reduce(rest, first, fn clause, acc -> dynamic([d], ^acc or ^clause) end)
    end
  end

  defp maybe_add_clause(clauses, true, fun), do: [fun.() | clauses]
  defp maybe_add_clause(clauses, false, _fun), do: clauses

  defp maybe_filter_kinds(query, kinds) when is_list(kinds) and kinds != [],
    do: where(query, [d], d.kind in ^kinds)

  defp maybe_filter_kinds(query, _), do: query

  defp maybe_filter_space(query, space_id) when is_binary(space_id) and space_id != "",
    do: where(query, [d], d.space_id == ^space_id)

  defp maybe_filter_space(query, _), do: query

  defp escape_like(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp normalize_highlight(nil, fallback), do: fallback
  defp normalize_highlight("", fallback), do: fallback
  defp normalize_highlight(value, _fallback), do: value

  defp normalize_snippet(nil), do: ""
  defp normalize_snippet(value) when is_binary(value), do: String.trim(value)

  defp to_float(value) when is_float(value), do: value
  defp to_float(value) when is_integer(value), do: value / 1
  defp to_float(%Decimal{} = value), do: Decimal.to_float(value)
  defp to_float(_), do: 0.0
end
