defmodule Backend.Search.Meilisearch do
  @moduledoc """
  Meilisearch backend adapter implementing `Backend.Search.Backend`.

  Demonstrates how the structural permission model (`workspace_id`, `space_id`,
  `permission_root_id`, `app_ancestor_id`, `ancestor_ids`, `resource_id`) pre-filters cleanly in
  an external search engine without storing per-user or per-group ACL lists on documents.
  """

  @behaviour Backend.Search.Backend

  require Logger

  @highlight_start "\u0002"
  @highlight_end "\u0003"
  @default_index "draftet_search"
  @default_url "http://127.0.0.1:7700"
  @max_query_chars 200
  @upsert_chunk_size 200
  @delete_chunk_size 500
  @ready_table :backend_meilisearch_ready

  @impl true
  def name, do: "meilisearch"

  @impl true
  def ensure_ready do
    cfg = config()
    do_ensure_ready(cfg)
  end

  defp do_ensure_ready(cfg) do
    index = cfg.index

    # Create index if it doesn't exist yet (409 / task index_already_exists is fine)
    _ = request(:post, "/indexes", %{"uid" => index, "primaryKey" => "id"}, cfg)

    settings = %{
      "searchableAttributes" => ["title", "body"],
      "filterableAttributes" => [
        "workspace_id",
        "space_id",
        "permission_root_id",
        "app_ancestor_id",
        "ancestor_ids",
        "resource_id",
        "kind",
        "indexed_at_ts"
      ],
      "sortableAttributes" => ["doc_updated_at_ts"],
      "displayedAttributes" => [
        "id",
        "workspace_id",
        "space_id",
        "resource_id",
        "permission_root_id",
        "app_ancestor_id",
        "ancestor_ids",
        "kind",
        "entity_id",
        "title",
        "body",
        "metadata",
        "doc_updated_at"
      ]
    }

    case request(:patch, "/indexes/#{index}/settings", settings, cfg) do
      {:ok, %{"taskUid" => task_uid}} ->
        with :ok <- wait_for_task(task_uid, cfg) do
          mark_ready(cfg)
          :ok
        end

      {:ok, _} ->
        mark_ready(cfg)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def upsert(_workspace_id, []), do: :ok

  def upsert(_workspace_id, docs) when is_list(docs) do
    cfg = config()

    with :ok <- maybe_ensure_ready(cfg) do
      docs
      |> Enum.chunk_every(@upsert_chunk_size)
      |> Enum.reduce_while(:ok, fn chunk, :ok ->
        payload = Enum.map(chunk, &encode_document/1)

        case request(:post, "/indexes/#{cfg.index}/documents?primaryKey=id", payload, cfg) do
          {:ok, %{"taskUid" => task_uid}} ->
            if cfg.wait_tasks do
              case wait_for_task(task_uid, cfg) do
                :ok -> {:cont, :ok}
                {:error, _} = err -> {:halt, err}
              end
            else
              {:cont, :ok}
            end

          {:ok, _} ->
            {:cont, :ok}

          {:error, _} = err ->
            {:halt, err}
        end
      end)
    end
  end

  @impl true
  def delete(_workspace_id, []), do: :ok

  def delete(_workspace_id, doc_ids) when is_list(doc_ids) do
    cfg = config()

    with :ok <- maybe_ensure_ready(cfg) do
      doc_ids
      |> Enum.chunk_every(@delete_chunk_size)
      |> Enum.reduce_while(:ok, fn chunk, :ok ->
        case request(:post, "/indexes/#{cfg.index}/documents/delete-batch", chunk, cfg) do
          {:ok, %{"taskUid" => task_uid}} ->
            if cfg.wait_tasks do
              case wait_for_task(task_uid, cfg) do
                :ok -> {:cont, :ok}
                {:error, _} = err -> {:halt, err}
              end
            else
              {:cont, :ok}
            end

          {:ok, _} ->
            {:cont, :ok}

          {:error, _} = err ->
            {:halt, err}
        end
      end)
    end
  end

  @impl true
  def delete_workspace(workspace_id) when is_binary(workspace_id) do
    cfg = config()

    with :ok <- maybe_ensure_ready(cfg) do
      body = %{"filter" => ~s(workspace_id = "#{escape_filter_value(workspace_id)}")}

      case request(:post, "/indexes/#{cfg.index}/documents/delete", body, cfg) do
        {:ok, %{"taskUid" => task_uid}} ->
          if cfg.wait_tasks, do: wait_for_task(task_uid, cfg), else: :ok

        {:ok, _} ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def delete_older_than(workspace_id, %DateTime{} = cutoff) when is_binary(workspace_id) do
    cfg = config()

    with :ok <- maybe_ensure_ready(cfg) do
      cutoff_ms = DateTime.to_unix(cutoff, :millisecond)

      body = %{
        "filter" =>
          ~s(workspace_id = "#{escape_filter_value(workspace_id)}" AND indexed_at_ts < #{cutoff_ms})
      }

      case request(:post, "/indexes/#{cfg.index}/documents/delete", body, cfg) do
        {:ok, %{"taskUid" => task_uid}} ->
          if cfg.wait_tasks, do: wait_for_task(task_uid, cfg), else: :ok

        {:ok, _} ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def search(workspace_id, raw_query, scope, opts \\ []) do
    query_str = raw_query |> to_string() |> String.trim() |> String.slice(0, @max_query_chars)

    if query_str == "" or scope.empty? do
      {:ok, []}
    else
      cfg = config()

      with :ok <- maybe_ensure_ready(cfg) do
        filter = build_filter(workspace_id, scope, opts)
        limit = Keyword.get(opts, :limit, 40)
        offset = Keyword.get(opts, :offset, 0)

        body = %{
          "q" => query_str,
          "filter" => filter,
          "limit" => limit,
          "offset" => offset,
          "attributesToCrop" => ["body"],
          "cropLength" => 24,
          "cropMarker" => "…",
          "attributesToHighlight" => ["title", "body"],
          "highlightPreTag" => @highlight_start,
          "highlightPostTag" => @highlight_end,
          "showRankingScore" => true
        }

        case request(:post, "/indexes/#{cfg.index}/search", body, cfg) do
          {:ok, %{"hits" => hits}} when is_list(hits) ->
            {:ok, Enum.map(hits, &decode_hit/1)}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  @impl true
  def highlight_hits(_workspace_id, _query, hits), do: hits

  @doc """
  Compiles a structural permission scope and optional kind/space filters into a Meilisearch
  filter expression. Exported for direct unit testing.
  """
  def build_filter(workspace_id, scope, opts \\ []) do
    perm_clauses =
      []
      |> maybe_add(scope.owner_space_ids != [], fn ->
        "space_id IN #{encode_in_list(scope.owner_space_ids)}"
      end)
      |> maybe_add(Map.get(scope, :edit_space_ids, []) != [], fn ->
        "(space_id IN #{encode_in_list(scope.edit_space_ids)} AND permission_root_id IS NULL)"
      end)
      |> maybe_add(scope.shared_space_ids != [], fn ->
        "(space_id IN #{encode_in_list(scope.shared_space_ids)} AND permission_root_id IS NULL AND app_ancestor_id IS NULL)"
      end)
      |> maybe_add(Map.get(scope, :edit_subtree_ids, []) != [], fn ->
        "ancestor_ids IN #{encode_in_list(scope.edit_subtree_ids)}"
      end)
      |> maybe_add(scope.granted_subtree_ids != [], fn ->
        "(ancestor_ids IN #{encode_in_list(scope.granted_subtree_ids)} AND app_ancestor_id IS NULL)"
      end)
      |> maybe_add(Map.get(scope, :granted_app_subtree_ids, []) != [], fn ->
        "ancestor_ids IN #{encode_in_list(scope.granted_app_subtree_ids)}"
      end)
      |> maybe_add(scope.granted_exact_ids != [], fn ->
        "resource_id IN #{encode_in_list(scope.granted_exact_ids)}"
      end)
      |> Enum.reverse()

    parts = [~s(workspace_id = "#{escape_filter_value(workspace_id)}")]

    parts =
      case perm_clauses do
        [] -> parts ++ ["workspace_id IS NULL"]
        list -> parts ++ ["(#{Enum.join(list, " OR ")})"]
      end

    parts =
      case Keyword.get(opts, :kinds) do
        kinds when is_list(kinds) and kinds != [] ->
          parts ++ ["kind IN #{encode_in_list(kinds)}"]

        _ ->
          parts
      end

    parts =
      case Keyword.get(opts, :space_id) do
        space_id when is_binary(space_id) and space_id != "" ->
          parts ++ [~s(space_id = "#{escape_filter_value(space_id)}")]

        _ ->
          parts
      end

    Enum.join(parts, " AND ")
  end

  defp maybe_ensure_ready(cfg) do
    ensure_ready_table()
    key = {cfg.url, cfg.index}

    case :ets.lookup(@ready_table, key) do
      [{^key, true}] -> :ok
      [] -> do_ensure_ready(cfg)
    end
  end

  defp mark_ready(cfg) do
    ensure_ready_table()
    :ets.insert(@ready_table, {{cfg.url, cfg.index}, true})
    :ok
  end

  defp ensure_ready_table do
    if :ets.whereis(@ready_table) == :undefined do
      try do
        :ets.new(@ready_table, [:named_table, :public, :set, read_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp encode_document(doc) do
    doc_updated_at = doc[:doc_updated_at] || DateTime.utc_now()
    indexed_at = doc[:updated_at] || DateTime.utc_now()

    %{
      "id" => doc.id,
      "workspace_id" => doc.workspace_id,
      "space_id" => doc.space_id,
      "resource_id" => doc.resource_id,
      "permission_root_id" => doc.permission_root_id,
      "app_ancestor_id" => doc[:app_ancestor_id],
      "ancestor_ids" => doc.ancestor_ids || [doc.resource_id],
      "kind" => doc.kind,
      "entity_id" => doc.entity_id,
      "title" => doc.title || "",
      "body" => doc.body || "",
      "metadata" => doc.metadata || %{},
      "doc_updated_at" => DateTime.to_iso8601(doc_updated_at),
      "doc_updated_at_ts" => DateTime.to_unix(doc_updated_at, :millisecond),
      "indexed_at_ts" => DateTime.to_unix(indexed_at, :millisecond)
    }
  end

  defp decode_hit(hit) do
    formatted = Map.get(hit, "_formatted") || %{}

    %{
      id: hit["id"],
      kind: hit["kind"],
      entity_id: hit["entity_id"],
      resource_id: hit["resource_id"],
      space_id: hit["space_id"],
      title: hit["title"] || "",
      title_highlight: formatted["title"] || hit["title"] || "",
      snippet: String.trim(formatted["body"] || ""),
      metadata: hit["metadata"] || %{},
      doc_updated_at: parse_datetime(hit["doc_updated_at"]),
      score: hit["_rankingScore"] || 0.0
    }
  end

  defp parse_datetime(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_), do: nil

  defp encode_in_list(values) do
    items = Enum.map_join(values, ", ", &~s("#{escape_filter_value(&1)}"))
    "[#{items}]"
  end

  defp escape_filter_value(val) do
    val
    |> to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  defp maybe_add(list, true, fun), do: [fun.() | list]
  defp maybe_add(list, false, _fun), do: list

  defp wait_for_task(task_uid, cfg, attempts \\ 60) do
    if attempts <= 0 do
      {:error, :meilisearch_task_timeout}
    else
      case request(:get, "/tasks/#{task_uid}", nil, cfg) do
        {:ok, %{"status" => "succeeded"}} ->
          :ok

        {:ok, %{"status" => "failed", "error" => error}} ->
          {:error, {:meilisearch_task_failed, error}}

        {:ok, %{"status" => status}} when status in ["enqueued", "processing"] ->
          Process.sleep(25)
          wait_for_task(task_uid, cfg, attempts - 1)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp request(method, path, body, cfg) do
    url = String.trim_trailing(cfg.url, "/") <> path

    headers =
      if is_binary(cfg.api_key) and cfg.api_key != "" do
        [{"authorization", "Bearer #{cfg.api_key}"}]
      else
        []
      end

    opts =
      [
        method: method,
        url: url,
        headers: headers,
        connect_options: [timeout: min(cfg.timeout_ms, 2_000)],
        receive_timeout: cfg.timeout_ms,
        retry: false
      ]
      |> then(fn list -> if is_nil(body), do: list, else: Keyword.put(list, :json, body) end)

    case Req.request(opts) do
      {:ok, %{status: status, body: resp_body}} when status in 200..299 ->
        {:ok, resp_body}

      {:ok, %{status: status, body: resp_body}} ->
        Logger.warning("Meilisearch #{method} #{path} returned #{status}: #{inspect(resp_body)}")
        {:error, {:http_status, status, resp_body}}

      {:error, reason} ->
        Logger.warning("Meilisearch #{method} #{path} failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp config do
    opts = Application.get_env(:backend, __MODULE__, [])

    %{
      url: Keyword.get(opts, :url) || @default_url,
      api_key: Keyword.get(opts, :api_key),
      index: Keyword.get(opts, :index) || @default_index,
      wait_tasks: Keyword.get(opts, :wait_tasks, false),
      timeout_ms: Keyword.get(opts, :timeout_ms, 5_000)
    }
  end
end
