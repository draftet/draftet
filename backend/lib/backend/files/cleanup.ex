defmodule Backend.Files.Cleanup do
  @moduledoc """
  Garbage collector for unreferenced `Backend.Files.FileAsset` records and their backing blobs.

  Sweeps assets older than the configured grace period (default 24 hours, avoiding races with
  in-flight uploads) that are no longer referenced by any alive block, `:file` table cell on an
  alive row/table, custom emoji, agent HTML activity, or workspace user avatar.
  """

  alias Backend.Files
  alias Backend.Files.{FileAsset, Storage}
  alias Backend.Repo

  @default_grace_seconds 86_400
  @default_pending_grace_seconds 7_200
  @default_batch_size 100
  @max_batches_per_run 50

  def run(opts \\ []) do
    grace_seconds =
      Keyword.get(
        opts,
        :grace_seconds,
        Application.get_env(:backend, :file_orphan_grace_seconds, @default_grace_seconds)
      )

    pending_grace_seconds =
      Keyword.get(
        opts,
        :pending_grace_seconds,
        Application.get_env(:backend, :file_pending_grace_seconds, @default_pending_grace_seconds)
      )

    batch_size = Keyword.get(opts, :batch_size, @default_batch_size)
    now = DateTime.utc_now()
    cutoff = DateTime.add(now, -grace_seconds, :second)
    pending_cutoff = DateTime.add(now, -pending_grace_seconds, :second)

    stats = sweep_batches(cutoff, pending_cutoff, batch_size, 0, %{deleted: 0, skipped: 0})
    stale_temps = Storage.sweep_stale_temps()
    Map.put(stats, :stale_temps, stale_temps)
  end

  defp sweep_batches(_cutoff, _pending_cutoff, _batch_size, batches, acc)
       when batches >= @max_batches_per_run,
       do: acc

  defp sweep_batches(cutoff, pending_cutoff, batch_size, batches, acc) do
    candidates = find_orphan_candidates(cutoff, pending_cutoff, batch_size)

    if candidates == [] do
      acc
    else
      acc =
        Enum.reduce(candidates, acc, fn asset, %{deleted: d, skipped: s} ->
          result =
            if asset.status == "pending" do
              Files.delete_expired_pending(asset)
            else
              Files.delete_unreferenced(asset)
            end

          case result do
            :ok -> %{deleted: d + 1, skipped: s}
            {:error, :file_in_use} -> %{deleted: d, skipped: s + 1}
            {:error, _reason} -> %{deleted: d, skipped: s + 1}
          end
        end)

      if length(candidates) < batch_size do
        acc
      else
        sweep_batches(cutoff, pending_cutoff, batch_size, batches + 1, acc)
      end
    end
  end

  defp find_orphan_candidates(cutoff, pending_cutoff, limit) do
    sql = """
    SELECT a.id
    FROM file_assets AS a
    WHERE (
        (a.status = 'pending' AND a.inserted_at <= $2)
        OR (a.status <> 'pending' AND a.inserted_at <= $1)
      )
      AND NOT EXISTS (
        SELECT 1 FROM blocks AS b
        WHERE b.workspace_id = a.workspace_id
          AND (
            b.properties->>'fileAssetId' = a.id::text
            OR b.properties->>'icon' = ('file:' || a.id::text)
          )
      )
      AND NOT EXISTS (
        SELECT 1
        FROM blocks AS t
        JOIN table_fields AS f
          ON f.table_id = t.id AND f.workspace_id = t.workspace_id
          AND f.type = 'file'
        JOIN table_rows AS r
          ON r.table_id = t.id AND r.workspace_id = t.workspace_id
        WHERE t.workspace_id = a.workspace_id
          AND t.type = 'table'
          AND r.cell_values ? f.id::text
          AND (r.cell_values -> f.id::text) ? a.id::text
      )
      AND NOT EXISTS (
        SELECT 1 FROM page_edits AS pe
        WHERE pe.workspace_id = a.workspace_id
          AND (
            pe.value_before->'properties'->>'fileAssetId' = a.id::text
            OR pe.value_before->'properties'->>'icon' = ('file:' || a.id::text)
            OR pe.value_after->'properties'->>'fileAssetId' = a.id::text
            OR pe.value_after->'properties'->>'icon' = ('file:' || a.id::text)
          )
      )
      AND NOT EXISTS (
        SELECT 1 FROM custom_emojis AS e
        WHERE e.file_asset_id = a.id
      )
      AND NOT EXISTS (
        SELECT 1 FROM agent_activities AS act
        WHERE act.kind = 'html'
          AND act.data->>'fileId' = a.id::text
      )
      AND NOT EXISTS (
        SELECT 1 FROM workspace_users AS u
        WHERE u.workspace_id = a.workspace_id
          AND u.avatar IN (a.id::text, 'file:' || a.id::text, '/api/files/' || a.id::text)
      )
    ORDER BY a.inserted_at ASC
    LIMIT $3
    """

    rows = Repo.query!(sql, [cutoff, pending_cutoff, limit]).rows
    ids = Enum.map(rows, fn [raw_id] -> Ecto.UUID.load!(raw_id) end)

    if ids == [] do
      []
    else
      import Ecto.Query
      Repo.all(from a in FileAsset, where: a.id in ^ids)
    end
  end
end
