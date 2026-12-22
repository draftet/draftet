defmodule Backend.RateLimit do
  @moduledoc """
  Shared per-workspace / per-actor rate limiter backed by ETS and configured centrally via
  `Backend.Limits`.
  """

  alias Backend.Limits

  @ets_table :backend_rate_limits
  @window_seconds 60

  @scope_keys %{
    app_api: :app_api_rpm,
    mcp: :mcp_rpm,
    uploads: :uploads_rpm,
    writes: :writes_rpm,
    trigger_fires: :trigger_fires_rpm,
    search: :search_rpm
  }

  def ets_table, do: @ets_table

  @doc """
  Checks and increments the per-minute rate limit for `{workspace_id, scope, actor_id}`.
  Reads the threshold from `Backend.Limits.get(workspace_id, limit_key)` (`nil` = unlimited).
  Returns `:ok` or `{:error, :rate_limited, retry_after_seconds}`.
  """
  def check(workspace_id, scope, actor_id, opts \\ [])
      when is_binary(workspace_id) and is_atom(scope) do
    limit =
      case Keyword.fetch(opts, :limit) do
        {:ok, explicit} ->
          explicit

        :error ->
          limit_key = Map.fetch!(@scope_keys, scope)
          Limits.get(workspace_id, limit_key)
      end

    check_with_limit(workspace_id, scope, actor_id, limit)
  end

  def check_with_limit(_workspace_id, _scope, _actor_id, nil), do: :ok
  def check_with_limit(_workspace_id, _scope, _actor_id, limit) when limit <= 0,
    do: {:error, :rate_limited, @window_seconds}

  def check_with_limit(workspace_id, scope, actor_id, limit) when is_integer(limit) do
    ensure_table()
    now = System.os_time(:second)
    bucket = div(now, @window_seconds)
    key = {workspace_id, scope, actor_id || :anon, bucket}

    count = :ets.update_counter(@ets_table, key, {2, 1}, {key, 0})
    maybe_prune(bucket)

    if count > limit do
      retry_after = max(@window_seconds - rem(now, @window_seconds), 1)
      {:error, :rate_limited, retry_after}
    else
      :ok
    end
  end

  @doc "Resets all rate-limit counters (for tests)."
  def reset_for_test do
    if :ets.whereis(@ets_table) != :undefined do
      :ets.delete_all_objects(@ets_table)
    end

    :ok
  end

  defp ensure_table do
    if :ets.whereis(@ets_table) == :undefined do
      try do
        :ets.new(@ets_table, [:named_table, :public, :set, write_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp maybe_prune(current_bucket) do
    if :ets.info(@ets_table, :size) > 20_000 do
      :ets.select_delete(@ets_table, [
        {{{:_, :_, :_, :"$1"}, :_}, [{:<, :"$1", current_bucket - 1}], [true]}
      ])
    end

    :ok
  end
end
