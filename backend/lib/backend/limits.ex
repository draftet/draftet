defmodule Backend.Limits do
  @moduledoc """
  Central limit, quota, and rate-limit configuration.

  Three tiers:
    1. **Platform Invariants (`invariants/0`)**: immutable app-store runtime bounds so apps
       behave identically across every cell and self-hosted instance.
    2. **Workspace Quotas (`for_workspace/1`)**: size-based DB/file quotas, concurrency caps,
       and retention bounds (`nil` = unlimited, the default for self-hosting). Merged from
       cell defaults (`Application.get_env(:backend, Backend.Limits)`) and per-workspace
       `workspaces.limits` overrides (pushed by the management app or set by an admin).
    3. **Rate Limits**: per-minute thresholds consumed by `Backend.RateLimit`.
  """

  import Ecto.Query

  alias Backend.Repo
  alias Backend.Workspaces.Workspace

  @ets_table :backend_workspace_limits_cache
  @pubsub_topic "workspace_limits"
  @valid_states ~w(active read_only suspended)

  # Tier 1: Immutable platform / app-store invariants.
  @invariants %{
    v8_heap_bytes: 64 * 1024 * 1024,
    query_compute_ms: 1_000,
    action_compute_ms: 5_000,
    action_wall_timeout_ms: 60_000,
    max_rows_read: 32_000,
    max_rows_written: 16_000,
    max_function_bytes: 16 * 1024 * 1024,
    max_row_doc_bytes: 1024 * 1024,
    max_ui_bundle_bytes: 2 * 1024 * 1024,
    max_functions_bundle_bytes: 1024 * 1024,
    max_fetch_body_bytes: 5 * 1024 * 1024,
    max_fetch_timeout_ms: 15_000,
    max_action_fetches: 32
  }

  # Tier 2 & 3 defaults (self-host friendly: quotas default to `nil` = unlimited unless set).
  @default_limits %{
    # Size-based quotas (bytes; `nil` = unlimited)
    max_db_bytes: nil,
    max_file_bytes: nil,
    max_app_file_bytes: 500 * 1024 * 1024,
    max_upload_bytes: 10 * 1024 * 1024,
    max_personal_space_db_bytes: nil,
    max_personal_space_file_bytes: nil,
    # Retention & resource caps (`nil` = unlimited)
    max_history_window_days: nil,
    max_members: nil,
    max_apps: nil,
    max_agents: nil,
    max_concurrent_actions: 4,
    # Rate limits (requests / minute; `nil` = unlimited)
    app_api_rpm: 300,
    mcp_rpm: 120,
    uploads_rpm: 30,
    writes_rpm: 600,
    trigger_fires_rpm: 20,
    search_rpm: 120
  }

  @limit_keys Map.keys(@default_limits)
  @personal_space_keys [:max_personal_space_db_bytes, :max_personal_space_file_bytes]

  @key_lookup Enum.reduce(@limit_keys, %{}, fn key, acc ->
                snake = Atom.to_string(key)
                [head | tail] = String.split(snake, "_")
                camel = Enum.join([head | Enum.map(tail, &String.capitalize/1)])

                acc
                |> Map.put(key, key)
                |> Map.put(snake, key)
                |> Map.put(camel, key)
              end)

  def ets_table, do: @ets_table
  def pubsub_topic, do: @pubsub_topic
  def valid_states, do: @valid_states
  def limit_keys, do: @limit_keys

  @doc "Immutable platform / app-store runtime invariants."
  def invariants, do: @invariants

  @doc "Cell-level default limits (`config/runtime.exs` overrides merged onto built-in defaults)."
  def defaults do
    configured = Application.get_env(:backend, __MODULE__, [])

    Enum.reduce(@limit_keys, @default_limits, fn key, acc ->
      case Keyword.fetch(configured, key) do
        {:ok, value} -> Map.put(acc, key, value)
        :error -> acc
      end
    end)
  end

  @doc """
  Resolved limits and state for `workspace_id`: `%{limits: %{...}, overrides: %{...}, state: ...}`.
  Cached in ETS and invalidated via `invalidate/1` (and PubSub across nodes in a cell).
  """
  def fetch(workspace_id) when is_binary(workspace_id) do
    case lookup_ets(workspace_id) do
      {:ok, entry} ->
        entry

      :miss ->
        entry = load_workspace_entry(workspace_id)
        put_ets(workspace_id, entry)
        entry
    end
  end

  @doc "Resolved limit map for `workspace_id` (`cell defaults < workspace.limits`)."
  def for_workspace(workspace_id) when is_binary(workspace_id) do
    fetch(workspace_id).limits
  end

  @doc "Returns a single resolved limit value for `workspace_id` (`nil` means unlimited)."
  def get(workspace_id, key) when is_binary(workspace_id) and is_atom(key) do
    Map.fetch!(for_workspace(workspace_id), key)
  end

  @doc "Returns the workspace's operational state (`\"active\" | \"read_only\" | \"suspended\"`)."
  def workspace_state(workspace_id) when is_binary(workspace_id) do
    fetch(workspace_id).state
  end

  @doc "Replaces or merges `workspaces.limits` (used by the Cell Control API)."
  def update_workspace_limits!(workspace_id, params, opts \\ [])
      when is_binary(workspace_id) and is_map(params) do
    replace? = Keyword.get(opts, :replace, false)
    workspace = Repo.get!(Workspace, workspace_id)

    base = if replace?, do: %{}, else: workspace.limits || %{}

    case normalize_limits_params(params, base, @limit_keys) do
      {:ok, next_stored} ->
        workspace
        |> Ecto.Changeset.change(limits: next_stored)
        |> Repo.update!()

        invalidate(workspace_id)
        fetch(workspace_id)

      {:error, errors} ->
        raise ArgumentError, format_errors(errors)
    end
  end

  @doc """
  Updates workspace-owner personal space caps (`maxPersonalSpaceDbBytes`,
  `maxPersonalSpaceFileBytes`). Caps are rejected if they exceed the workspace's overall quota.
  """
  def update_personal_space_limits!(%Workspace{} = workspace, params) when is_map(params) do
    resolved = for_workspace(workspace.id)
    base = workspace.limits || %{}

    with {:ok, next_stored} <- normalize_limits_params(params, base, @personal_space_keys),
         :ok <- validate_personal_within_workspace(next_stored, resolved) do
      workspace
      |> Ecto.Changeset.change(limits: next_stored)
      |> Repo.update!()

      invalidate(workspace.id)
      {:ok, fetch(workspace.id)}
    end
  end

  @doc "Updates workspace state (`\"active\" | \"read_only\" | \"suspended\"`)."
  def update_workspace_state!(workspace_id, state) when is_binary(workspace_id) do
    state = to_string(state)

    unless state in @valid_states do
      raise ArgumentError, "state must be one of #{Enum.join(@valid_states, ", ")}"
    end

    workspace = Repo.get!(Workspace, workspace_id)

    workspace
    |> Ecto.Changeset.change(state: state)
    |> Repo.update!()

    invalidate(workspace_id)
    fetch(workspace_id)
  end

  @doc "Drops the ETS cache entry for `workspace_id` and broadcasts invalidation to peer nodes."
  def invalidate(workspace_id) when is_binary(workspace_id) do
    delete_ets(workspace_id)

    if Process.whereis(Backend.PubSub) do
      Phoenix.PubSub.broadcast(
        Backend.PubSub,
        @pubsub_topic,
        {:workspace_limits_changed, workspace_id}
      )
    end

    :ok
  end

  @doc "Clears all cached entries (for tests or config changes)."
  def clear_cache do
    if :ets.whereis(@ets_table) != :undefined do
      :ets.delete_all_objects(@ets_table)
    end

    :ok
  end

  @doc "Serializes a limit map to camelCase keys for JSON APIs."
  def serialize_map(limits) when is_map(limits) do
    Map.new(limits, fn {k, v} -> {camelize(k), v} end)
  end

  def serialize_entry(%{limits: limits, overrides: overrides, state: state}) do
    %{
      state: state,
      limits: serialize_map(limits),
      overrides: serialize_map(overrides),
      defaults: serialize_map(defaults()),
      invariants: serialize_map(@invariants)
    }
  end

  ## Internals

  defp load_workspace_entry(workspace_id) do
    case Repo.one(
           from w in Workspace,
             where: w.id == ^workspace_id,
             select: {w.limits, w.state}
         ) do
      {stored, state} ->
        stored = stored || %{}
        resolved = merge_with_defaults(stored)
        overrides = normalize_stored_atoms(stored)
        %{limits: resolved, overrides: overrides, state: state || "active"}

      nil ->
        %{limits: defaults(), overrides: %{}, state: "active"}
    end
  end

  defp merge_with_defaults(stored) do
    Enum.reduce(defaults(), %{}, fn {key, default}, acc ->
      str_key = Atom.to_string(key)

      value =
        case Map.fetch(stored, str_key) do
          {:ok, "unlimited"} -> nil
          {:ok, nil} -> nil
          {:ok, v} when is_integer(v) and v >= 0 -> v
          _ -> default
        end

      Map.put(acc, key, value)
    end)
  end

  defp normalize_stored_atoms(stored) do
    for {k, v} <- stored,
        atom_key = Map.get(@key_lookup, k),
        not is_nil(atom_key),
        into: %{} do
      {atom_key, if(v == "unlimited", do: nil, else: v)}
    end
  end

  defp normalize_limits_params(params, base, allowed_keys) do
    allowed_set = MapSet.new(allowed_keys)

    Enum.reduce(params, {:ok, base, %{}}, fn {raw_key, raw_val}, {status, acc, errors} ->
      case Map.get(@key_lookup, raw_key) do
        nil ->
          {:error, acc, Map.put(errors, to_string(raw_key), ["unknown limit key"])}

        key ->
          if not MapSet.member?(allowed_set, key) do
            {:error, acc, Map.put(errors, to_string(raw_key), ["cannot be modified here"])}
          else
            str_key = Atom.to_string(key)

            case raw_val do
              nil ->
                {status, Map.delete(acc, str_key), errors}

              "unlimited" ->
                {status, Map.put(acc, str_key, "unlimited"), errors}

              val when is_integer(val) and val >= 0 ->
                {status, Map.put(acc, str_key, val), errors}

              _ ->
                {:error, acc,
                 Map.put(
                   errors,
                   to_string(raw_key),
                   ["must be a non-negative integer, null, or \"unlimited\""]
                 )}
            end
          end
      end
    end)
    |> case do
      {:ok, next, _} -> {:ok, next}
      {:error, _, errors} -> {:error, errors}
    end
  end

  defp validate_personal_within_workspace(next_stored, resolved) do
    db_cap = Map.get(next_stored, "max_personal_space_db_bytes")
    file_cap = Map.get(next_stored, "max_personal_space_file_bytes")

    errors =
      %{}
      |> maybe_cap_error(
        "maxPersonalSpaceDbBytes",
        db_cap,
        resolved.max_db_bytes,
        "cannot exceed workspace database storage limit"
      )
      |> maybe_cap_error(
        "maxPersonalSpaceFileBytes",
        file_cap,
        resolved.max_file_bytes,
        "cannot exceed workspace file storage limit"
      )

    if errors == %{}, do: :ok, else: {:error, errors}
  end

  defp maybe_cap_error(errors, field, val, ws_limit, msg)
       when is_integer(val) and is_integer(ws_limit) and val > ws_limit do
    Map.put(errors, field, [msg])
  end

  defp maybe_cap_error(errors, _field, _val, _ws_limit, _msg), do: errors

  defp format_errors(errors) do
    Enum.map_join(errors, "; ", fn {k, msgs} -> "#{k}: #{Enum.join(msgs, ", ")}" end)
  end

  defp camelize(key) do
    [head | tail] = key |> to_string() |> String.split("_")
    Enum.join([head | Enum.map(tail, &String.capitalize/1)])
  end

  defp lookup_ets(workspace_id) do
    if :ets.whereis(@ets_table) != :undefined do
      case :ets.lookup(@ets_table, workspace_id) do
        [{^workspace_id, entry}] -> {:ok, entry}
        [] -> :miss
      end
    else
      :miss
    end
  end

  defp put_ets(workspace_id, entry) do
    if :ets.whereis(@ets_table) != :undefined do
      :ets.insert(@ets_table, {workspace_id, entry})
    end

    :ok
  end

  defp delete_ets(workspace_id) do
    if :ets.whereis(@ets_table) != :undefined do
      :ets.delete(@ets_table, workspace_id)
    end

    :ok
  end
end
