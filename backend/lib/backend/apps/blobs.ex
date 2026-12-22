defmodule Backend.Apps.Blobs do
  @moduledoc """
  Workspace-scoped content-addressed blob storage for app deployment bundles (`functions` JS and
  `ui` HTML), backed by `Backend.Files.Storage` (local disk by default; S3/R2 when configured).

  Blobs are stored under `app_blobs/<workspace_id>/<prefix>/<sha256>` so workspaces never share
  storage objects or collide during GC. Each write records `last_written_at` in `app_blobs` so
  post-commit and periodic GC never delete blobs belonging to an in-flight deploy, while still
  sweeping blobs orphaned by rolled-back deploys or hard-deleted apps/workspaces.
  """

  import Ecto.Query
  require Logger

  alias Backend.Apps.Deployment
  alias Backend.Blocks.Block
  alias Backend.Files.Storage
  alias Backend.Repo

  @table :backend_app_blobs
  @meta_table :backend_app_blobs_meta
  @default_max_cache_bytes 64 * 1024 * 1024
  @default_max_cache_entries 512
  @default_grace_seconds 300
  @default_sweep_batch_size 100
  @max_sweep_batches 50
  @hash_re ~r/^[0-9a-f]{64}$/

  @doc "Called by `Backend.Functions.CacheStore` during application boot."
  def init_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    if :ets.whereis(@meta_table) == :undefined do
      :ets.new(@meta_table, [:named_table, :public, :set, read_concurrency: true])
      :ets.insert(@meta_table, {:bytes, 0})
      :ets.insert(@meta_table, {:seq, 0})
    end

    :ok
  end

  def valid_hash?(hash), do: is_binary(hash) and Regex.match?(@hash_re, hash)

  def sha256_hex(binary) when is_binary(binary) do
    :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
  end

  def storage_key(workspace_id, hash) when is_binary(workspace_id) and is_binary(hash) do
    unless valid_uuid?(workspace_id), do: raise(ArgumentError, "invalid workspace_id for app blob")
    unless valid_hash?(hash), do: raise(ArgumentError, "invalid app blob hash")
    <<prefix::binary-size(2), _::binary>> = hash
    "app_blobs/#{workspace_id}/#{prefix}/#{hash}"
  end

  @doc """
  Stores `binary` under its workspace-scoped content-addressed SHA-256 key.
  Records `last_written_at` in `app_blobs` BEFORE writing to storage so concurrent GC sees
  the grace window, and runs storage I/O outside any caller DB transaction.

  Returns `{nil, 0}` for empty binaries, or `{hash, byte_size}` on success.
  """
  def put_blob!(_workspace_id, ""), do: {nil, 0}

  def put_blob!(workspace_id, binary) when is_binary(workspace_id) and is_binary(binary) do
    hash = sha256_hex(binary)
    size = byte_size(binary)
    key = storage_key(workspace_id, hash)

    touch_blob_record!(workspace_id, hash, size)

    case Storage.put_binary(key, binary) do
      :ok ->
        cache_put(workspace_id, hash, binary)
        {hash, size}

      {:error, reason} ->
        raise "failed to store app blob #{hash}: #{inspect(reason)}"
    end
  end

  @doc "Stores a map of `%{entry => html}` UI bundles and returns `{ui_hashes, total_bytes}`."
  def put_ui_entries!(workspace_id, ui) when is_binary(workspace_id) and is_map(ui) do
    Enum.reduce(ui, {%{}, 0}, fn {entry, html}, {hashes, total_bytes} ->
      if is_binary(html) and html != "" do
        {hash, bytes} = put_blob!(workspace_id, html)
        {Map.put(hashes, entry, hash), total_bytes + bytes}
      else
        {hashes, total_bytes}
      end
    end)
  end

  @doc "Fetches a workspace-scoped blob by SHA-256 hash, consulting the bounded ETS cache first."
  def fetch_blob(_workspace_id, nil), do: {:ok, ""}

  def fetch_blob(workspace_id, hash) when is_binary(workspace_id) and is_binary(hash) do
    cond do
      not valid_uuid?(workspace_id) ->
        {:error, :invalid_workspace_id}

      not valid_hash?(hash) ->
        {:error, :invalid_hash}

      true ->
        case cache_get(workspace_id, hash) do
          {:ok, data} ->
            {:ok, data}

          :miss ->
            case Storage.fetch(storage_key(workspace_id, hash)) do
              {:ok, data} ->
                if sha256_hex(data) == hash do
                  cache_put(workspace_id, hash, data)
                  {:ok, data}
                else
                  {:error, :corrupt_blob}
                end

              {:error, reason} ->
                {:error, reason}
            end
        end
    end
  end

  def fetch_blob!(workspace_id, hash) do
    case fetch_blob(workspace_id, hash) do
      {:ok, data} -> data
      {:error, reason} -> raise "missing app blob #{inspect(hash)}: #{inspect(reason)}"
    end
  end

  @doc """
  Fetches all UI entries from a `%{entry => hash}` map. Returns `{:ok, %{entry => html}}` or
  `{:error, reason}` if any referenced blob is missing or unreadable.
  """
  def fetch_ui_entries(workspace_id, ui_hashes)
      when is_binary(workspace_id) and is_map(ui_hashes) do
    Enum.reduce_while(ui_hashes, {:ok, %{}}, fn {entry, hash}, {:ok, acc} ->
      case fetch_blob(workspace_id, hash) do
        {:ok, ""} -> {:cont, {:ok, acc}}
        {:ok, html} -> {:cont, {:ok, Map.put(acc, entry, html)}}
        {:error, reason} -> {:halt, {:error, {entry, hash, reason}}}
      end
    end)
  end

  def fetch_ui_entries(_workspace_id, nil), do: {:ok, %{}}
  def fetch_ui_entries(_workspace_id, _other), do: {:error, :invalid_ui_hashes}

  @doc "Verifies that every blob referenced by `deployment` is readable in storage."
  def verify_deployment_blobs!(%Deployment{} = deployment) do
    for hash <- deployment_hashes(deployment) do
      case fetch_blob(deployment.workspace_id, hash) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          raise ArgumentError,
                "Deployment v#{deployment.version} cannot be restored because blob #{hash} is unavailable (#{inspect(reason)})"
      end
    end

    :ok
  end

  @doc "Looks up total byte size for a set of hashes from `app_blobs` (falling back to fetching)."
  def total_byte_size(_workspace_id, []), do: 0

  def total_byte_size(workspace_id, hashes) when is_binary(workspace_id) and is_list(hashes) do
    valid = hashes |> Enum.filter(&valid_hash?/1)

    if valid == [] do
      0
    else
      uniq = Enum.uniq(valid)
      ws_bin = Ecto.UUID.dump!(workspace_id)

      sizes_by_hash =
        Repo.query!(
          "SELECT hash, byte_size FROM app_blobs WHERE workspace_id = $1 AND hash = ANY($2)",
          [ws_bin, uniq]
        ).rows
        |> Map.new(fn [h, s] -> {h, s} end)

      Enum.reduce(valid, 0, fn h, acc ->
        case Map.fetch(sizes_by_hash, h) do
          {:ok, s} -> acc + s
          :error -> acc + byte_size(fetch_blob!(workspace_id, h))
        end
      end)
    end
  end

  @doc "Collects all blob hashes referenced by a deployment row."
  def deployment_hashes(%Deployment{} = d) do
    ui_vals = if is_map(d.ui_blob_hashes), do: Map.values(d.ui_blob_hashes), else: []

    ([d.functions_blob_hash] ++ ui_vals)
    |> Enum.filter(&valid_hash?/1)
    |> Enum.uniq()
  end

  @doc """
  Deletes any hashes in `candidate_hashes` for `workspace_id` that are no longer referenced by
  any `app_deployments` row or alive `:app` block AND whose `last_written_at` is older than the
  grace period. Must ONLY be called outside an open deploy/delete transaction (post-commit).
  """
  def delete_unreferenced_blobs!(workspace_id, candidate_hashes, opts \\ [])

  def delete_unreferenced_blobs!(workspace_id, candidate_hashes, opts)
      when is_binary(workspace_id) and is_list(candidate_hashes) do
    hashes = candidate_hashes |> Enum.filter(&valid_hash?/1) |> Enum.uniq()

    if hashes == [] do
      :ok
    else
      grace_seconds =
        Keyword.get(
          opts,
          :grace_seconds,
          Application.get_env(:backend, :app_blob_gc_grace_seconds, @default_grace_seconds)
        )

      cutoff = DateTime.add(DateTime.utc_now(), -grace_seconds, :second)

      for hash <- hashes do
        _ = maybe_delete_blob(workspace_id, hash, cutoff)
      end

      :ok
    end
  end

  @doc """
  Periodic mark-and-sweep garbage collector for orphaned `app_blobs` across all workspaces
  (covers rolled-back deploys, blobs skipped during the immediate GC grace window, and
  hard-deleted apps/workspaces).
  """
  def sweep_orphans(opts \\ []) do
    grace_seconds =
      Keyword.get(
        opts,
        :grace_seconds,
        Application.get_env(:backend, :app_blob_gc_grace_seconds, @default_grace_seconds)
      )

    batch_size = Keyword.get(opts, :batch_size, @default_sweep_batch_size)
    cutoff = DateTime.add(DateTime.utc_now(), -grace_seconds, :second)

    sweep_batches(cutoff, batch_size, 0, %{deleted: 0, skipped: 0, errors: 0})
  end

  defp sweep_batches(_cutoff, _batch_size, batches, acc) when batches >= @max_sweep_batches,
    do: acc

  defp sweep_batches(cutoff, batch_size, batches, acc) do
    candidates = find_orphan_candidates(cutoff, batch_size)

    if candidates == [] do
      acc
    else
      acc =
        Enum.reduce(candidates, acc, fn {workspace_id, hash}, acc ->
          case maybe_delete_blob(workspace_id, hash, cutoff) do
            :deleted -> %{acc | deleted: acc.deleted + 1}
            :skipped -> %{acc | skipped: acc.skipped + 1}
            {:error, _} -> %{acc | errors: acc.errors + 1}
          end
        end)

      if length(candidates) < batch_size do
        acc
      else
        sweep_batches(cutoff, batch_size, batches + 1, acc)
      end
    end
  end

  defp find_orphan_candidates(cutoff, limit) do
    sql = """
    SELECT ab.workspace_id, ab.hash
    FROM app_blobs AS ab
    WHERE ab.last_written_at <= $1
      AND NOT EXISTS (
        SELECT 1 FROM app_deployments AS d
        WHERE d.workspace_id = ab.workspace_id
          AND (
            d.functions_blob_hash = ab.hash
            OR EXISTS (
              SELECT 1 FROM jsonb_each_text(d.ui_blob_hashes) AS kv
              WHERE kv.value = ab.hash
            )
          )
      )
      AND NOT EXISTS (
        SELECT 1 FROM blocks AS b
        WHERE b.workspace_id = ab.workspace_id
          AND b.type = 'app'
          AND b.alive = true
          AND (
            b.properties->>'functionsHash' = ab.hash
            OR (
              jsonb_typeof(b.properties->'uiHashes') = 'object'
              AND EXISTS (
                SELECT 1 FROM jsonb_each_text(b.properties->'uiHashes') AS kv
                WHERE kv.value = ab.hash
              )
            )
          )
      )
    ORDER BY ab.last_written_at ASC
    LIMIT $2
    """

    Repo.query!(sql, [cutoff, limit]).rows
    |> Enum.map(fn [ws_bin, hash] -> {Ecto.UUID.load!(ws_bin), hash} end)
  end

  defp maybe_delete_blob(workspace_id, hash, cutoff) do
    ws_bin = Ecto.UUID.dump!(workspace_id)

    case Repo.transaction(fn ->
           lock_blob!(workspace_id, hash)

           recently_written? =
             case Repo.query!(
                    "SELECT last_written_at > $3 FROM app_blobs WHERE workspace_id = $1 AND hash = $2",
                    [ws_bin, hash, cutoff]
                  ).rows do
               [[true]] -> true
               _ -> false
             end

           cond do
             recently_written? ->
               :skipped

             blob_referenced?(workspace_id, hash) ->
               :skipped

             true ->
               case Storage.delete(storage_key(workspace_id, hash)) do
                 :ok ->
                   Repo.query!(
                     "DELETE FROM app_blobs WHERE workspace_id = $1 AND hash = $2",
                     [ws_bin, hash]
                   )

                   cache_delete(workspace_id, hash)
                   :deleted

                 {:error, reason} ->
                   Logger.warning(
                     "Failed to delete app blob #{workspace_id}/#{hash}: #{inspect(reason)}"
                   )

                   {:error, reason}
               end
           end
         end) do
      {:ok, outcome} -> outcome
      {:error, reason} -> {:error, reason}
    end
  end

  defp touch_blob_record!(workspace_id, hash, size) do
    ws_bin = Ecto.UUID.dump!(workspace_id)
    now = DateTime.utc_now()

    {:ok, _} =
      Repo.transaction(fn ->
        lock_blob!(workspace_id, hash)

        Repo.query!(
          """
          INSERT INTO app_blobs (workspace_id, hash, byte_size, last_written_at)
          VALUES ($1, $2, $3, $4)
          ON CONFLICT (workspace_id, hash)
          DO UPDATE SET byte_size = EXCLUDED.byte_size, last_written_at = EXCLUDED.last_written_at
          """,
          [ws_bin, hash, size, now]
        )
      end)

    :ok
  end

  defp lock_blob!(workspace_id, hash) do
    Repo.query!(
      "SELECT pg_advisory_xact_lock(hashtextextended('app_blob:' || $1 || ':' || $2, 0))",
      [workspace_id, hash]
    )
  end

  defp blob_referenced?(workspace_id, hash) do
    dep_fn? =
      Repo.exists?(
        from d in Deployment,
          where: d.workspace_id == ^workspace_id and d.functions_blob_hash == ^hash
      )

    dep_fn? or
      Repo.exists?(
        from d in Deployment,
          where:
            d.workspace_id == ^workspace_id and
              fragment(
                "EXISTS (SELECT 1 FROM jsonb_each_text(?) kv WHERE kv.value = ?)",
                d.ui_blob_hashes,
                ^hash
              )
      ) or
      Repo.exists?(
        from b in Block,
          where:
            b.workspace_id == ^workspace_id and b.type == :app and b.alive == true and
              fragment("?->>'functionsHash' = ?", b.properties, ^hash)
      ) or
      Repo.exists?(
        from b in Block,
          where:
            b.workspace_id == ^workspace_id and b.type == :app and b.alive == true and
              fragment(
                "jsonb_typeof(?->'uiHashes') = 'object' AND EXISTS (SELECT 1 FROM jsonb_each_text(?->'uiHashes') kv WHERE kv.value = ?)",
                b.properties,
                b.properties,
                ^hash
              )
      )
  end

  defp valid_uuid?(id) do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> true
      :error -> false
    end
  end

  ## Bounded byte-limited LRU cache (owned exclusively by Backend.Functions.CacheStore)

  defp max_cache_bytes do
    Application.get_env(:backend, :app_blob_cache_max_bytes, @default_max_cache_bytes)
  end

  defp max_cache_entries do
    Application.get_env(:backend, :app_blob_cache_max_entries, @default_max_cache_entries)
  end

  defp cache_ready? do
    :ets.whereis(@table) != :undefined and :ets.whereis(@meta_table) != :undefined
  end

  defp cache_get(workspace_id, hash) do
    if cache_ready?() do
      key = {workspace_id, hash}

      case :ets.lookup(@table, key) do
        [{^key, data, size, _seq}] ->
          seq = :ets.update_counter(@meta_table, :seq, 1)
          :ets.insert(@table, {key, data, size, seq})
          {:ok, data}

        [] ->
          :miss
      end
    else
      :miss
    end
  end

  defp cache_put(workspace_id, hash, data) do
    size = byte_size(data)
    limit_bytes = max_cache_bytes()

    if cache_ready?() and size <= limit_bytes do
      key = {workspace_id, hash}
      seq = :ets.update_counter(@meta_table, :seq, 1)

      old_size =
        case :ets.lookup(@table, key) do
          [{^key, _old_data, s, _old_seq}] -> s
          [] -> 0
        end

      :ets.insert(@table, {key, data, size, seq})
      total_bytes = :ets.update_counter(@meta_table, :bytes, size - old_size)
      evict_if_needed(total_bytes, limit_bytes, max_cache_entries())
    end

    :ok
  end

  defp cache_delete(workspace_id, hash) do
    if cache_ready?() do
      key = {workspace_id, hash}

      case :ets.take(@table, key) do
        [{^key, _data, size, _seq}] ->
          :ets.update_counter(@meta_table, :bytes, {2, -size, 0, 0})

        [] ->
          :ok
      end
    end

    :ok
  end

  defp evict_if_needed(total_bytes, limit_bytes, limit_entries) do
    entry_count = :ets.info(@table, :size) || 0

    if total_bytes > limit_bytes or entry_count > limit_entries do
      # Sort by access sequence ascending and evict oldest entries until back under budget.
      entries =
        :ets.foldl(
          fn {key, _data, size, seq}, acc -> [{seq, key, size} | acc] end,
          [],
          @table
        )
        |> Enum.sort()

      Enum.reduce_while(entries, {total_bytes, entry_count}, fn {_seq, key, _size},
                                                                {bytes_acc, count_acc} ->
        if bytes_acc <= limit_bytes and count_acc <= limit_entries do
          {:halt, :ok}
        else
          case :ets.take(@table, key) do
            [{^key, _data, removed_size, _seq}] ->
              next_bytes = :ets.update_counter(@meta_table, :bytes, {2, -removed_size, 0, 0})
              {:cont, {next_bytes, max(count_acc - 1, 0)}}

            [] ->
              {:cont, {bytes_acc, count_acc}}
          end
        end
      end)
    end
  end
end
